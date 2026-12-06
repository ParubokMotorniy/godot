#[compute]

#version 450

#VERSION_DEFINES

// Deferred shading pass: dispatched once per material slot (indirect, args from the sort pass), one thread per
// pixel of the slot's range in the pixel list. 

#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference_uvec2 : require

#define DEFERRED_SHADING_PASS

#include "../half_inc.glsl"
#include "deferred_records_inc.glsl"
#include "scene_vs_deferred_clustered_inc.glsl"

// Same as the forward stages, the generated user code references them (OUTPUT_IS_SRGB, IS_MULTIVIEW, CLIP_SPACE_FAR).
#define SHADER_IS_SRGB false
#define SHADER_SPACE_FAR 0.0
#define OUTPUT_IS_MULTIVIEW false

// TODO: scene_vs_deferred_clustered_lights_inc.glsl is fragment-only for now (the shadow filters read
// gl_FragCoord)

// DEFERRED_LOCAL_SIZE == VisibilityPreprocessor::RECONSTRUCT_LOCAL_SIZE (the sort pass computes the dispatch args with it).
layout(local_size_x = DEFERRED_LOCAL_SIZE, local_size_y = 1, local_size_z = 1) in;

layout(push_constant, std430) uniform Params {
	uint slot; // Material slot of this dispatch.
	uint draw_record_count;
	uint geometry_record_count;
	uint slot_count;
}
params;

/* Set 1 (render pass), deferred-only bindings, see RenderVsDeferredClustered::_setup_deferred_shading_uniform_set() */

layout(set = 1, binding = 22) uniform utexture2D visibility_buffer;

layout(set = 1, binding = 23, std430) restrict readonly buffer SlotCounts {
	uint data[];
}
slot_counts;

layout(set = 1, binding = 24, std430) restrict readonly buffer SlotOffsets {
	uint data[];
}
slot_offsets;

layout(set = 1, binding = 25, std430) restrict readonly buffer PixelList {
	uvec2 data[];
}
pixel_list;

layout(set = 1, binding = 26, std430) restrict readonly buffer DrawRecords {
	DrawRecord data[];
}
draw_records;

layout(set = 1, binding = 27, std430) restrict readonly buffer GeometryRecords {
	GeometryRecord data[];
}
geometry_records;

layout(rgba16f, set = 1, binding = 28) uniform restrict writeonly image2D color_output;

#ifdef MATERIAL_UNIFORMS_USED
/* clang-format off */
layout(set = MATERIAL_UNIFORM_SET, binding = 0, std140) uniform MaterialUniforms {
#MATERIAL_UNIFORMS
} material;
/* clang-format on */
#endif

#GLOBALS

void axis_angle_to_tbn(vec3 axis, float angle, out vec3 tangent, out vec3 binormal, out vec3 normal) {
	float c = cos(angle);
	float s = sin(angle);
	vec3 omc_axis = (1.0 - c) * axis;
	vec3 s_axis = s * axis;
	tangent = omc_axis.xxx * axis + vec3(c, -s_axis.z, s_axis.y);
	binormal = omc_axis.yyy * axis + vec3(s_axis.z, c, -s_axis.x);
	normal = omc_axis.zzz * axis + vec3(-s_axis.y, s_axis.x, c);
}

uint multimesh_stride(DrawRecord r) {
	uint stride = (r.flags & DRAW_FLAG_MULTIMESH_FORMAT_2D) != 0 ? 2 : 3;
	stride += (r.flags & DRAW_FLAG_MULTIMESH_HAS_COLOR) != 0 ? 1 : 0;
	stride += (r.flags & DRAW_FLAG_MULTIMESH_HAS_CUSTOM_DATA) != 0 ? 1 : 0;
	return stride;
}

#ifdef USE_DOUBLE_PRECISION
// Helper functions for emulating double precision when adding floats.
vec3 quick_two_sum(vec3 a, vec3 b, out vec3 out_p) {
	vec3 s = a + b;
	out_p = b - (s - a);
	return s;
}

vec3 two_sum(vec3 a, vec3 b, out vec3 out_p) {
	vec3 s = a + b;
	vec3 v = s - a;
	out_p = (a - (s - v)) + (b - v);
	return s;
}

vec3 double_add_vec3(vec3 base_a, vec3 prec_a, vec3 base_b, vec3 prec_b, out vec3 out_precision) {
	vec3 s, t, se, te;
	s = two_sum(base_a, base_b, se);
	t = two_sum(prec_a, prec_b, te);
	se += t;
	s = quick_two_sum(s, se, se);
	se += te;
	s = quick_two_sum(s, se, out_precision);
	return s;
}
#endif

// Mesh buffers are read as 32-bit words; 16-bit indices and UNORM16 data are unpacked by hand.
layout(buffer_reference, std430, buffer_reference_align = 4) readonly buffer U32Buf {
	uint d[];
};

uint ld(uvec2 p_addr, uint p_word) {
	return U32Buf(p_addr).d[p_word];
}

// Vertex indices of a triangle (list or strip); false for primitives that are not triangles or out of range.
bool fetch_tri(GeometryRecord r, uint p_prim, out uvec3 r_idx) {
	r_idx = uvec3(0u);
	if ((r.flags & GEOM_FLAG_NOT_TRIANGLES) != 0u) {
		// gl_PointSize (lines?) does not exist in compute
		// TODO: probably, route points through forward+
		return false;
	}
	uvec3 idx;
	if ((r.flags & GEOM_FLAG_STRIP) != 0u) {
		// Vulkan triangle strip: vertices (p, p+1, p+2), winding flipped for odd primitives.
		idx = (p_prim & 1u) == 0u ? uvec3(p_prim, p_prim + 1u, p_prim + 2u) : uvec3(p_prim + 1u, p_prim, p_prim + 2u);
	} else {
		idx = uvec3(p_prim * 3u, p_prim * 3u + 1u, p_prim * 3u + 2u);
	}
	uint limit = (r.flags & GEOM_FLAG_INDEXED) != 0u ? r.index_count : r.vertex_count;
	if (max(idx.x, max(idx.y, idx.z)) >= limit) {
		return false;
	}
	if ((r.flags & GEOM_FLAG_INDEXED) == 0u) {
		r_idx = idx;
		return true;
	}
	for (uint i = 0u; i < 3u; i++) {
		uint k = idx[i];
		if ((r.flags & GEOM_FLAG_INDEX16) != 0u) {
			uint w = ld(r.index_addr, k >> 1u);
			r_idx[i] = (k & 1u) == 0u ? (w & 0xFFFFu) : (w >> 16u);
		} else {
			r_idx[i] = ld(r.index_addr, k);
		}
	}
	return max(r_idx.x, max(r_idx.y, r_idx.z)) < r.vertex_count;
}

bool fetch_uv(GeometryRecord r, uint v, out vec2 uv)
{
	uv = vec2(0.0);
	if((r.flags & GEOM_FLAG_HAS_UV) != 0u)
	{
		uint uv_base = (r.uv_offset + (v * r.attrib_stride)) >> 2;
		if ((r.flags & GEOM_FLAG_COMPRESSED_UV) == 0u)
		{
			float u = uintBitsToFloat(ld(r.attrib_addr, uv_base));
			float v = uintBitsToFloat(ld(r.attrib_addr, uv_base + 1));
			uv = vec2(u,v);
			return true;
		}
		else
		{
			uv = unpackUnorm2x16(ld(r.attrib_addr, uv_base));
			return true;
		}
	}	

	return false;
}

bool fetch_uv2(GeometryRecord r, uint v, out vec2 uv)
{
	uv = vec2(0.0);
	if((r.flags & GEOM_FLAG_HAS_UV2) != 0u)
	{
		uint uv_base = (r.uv2_offset + (v * r.attrib_stride)) >> 2;
		if ((r.flags & GEOM_FLAG_COMPRESSED_UV) == 0u)
		{
			float u = uintBitsToFloat(ld(r.attrib_addr, uv_base));
			float v = uintBitsToFloat(ld(r.attrib_addr, uv_base + 1));
			uv = vec2(u,v);
			return true;
		}
		else
		{
			uv = unpackUnorm2x16(ld(r.attrib_addr, uv_base));
			return true;
		}
	}	

	return false;
}

// Vertex color, RGBA8 at the start of the attribute stream; white if the surface has none.
vec4 fetch_color(GeometryRecord r, uint v) {
	if ((r.flags & GEOM_FLAG_HAS_COLOR) == 0u) {
		return vec4(1.0);
	}
	return unpackUnorm4x8(ld(r.attrib_addr, (v * r.attrib_stride) >> 2u));
}

// Raw position attribute as the vertex input stage sees it (compressed: UNORM16 xyz in the AABB + tangent angle in w).
vec4 fetch_pos_raw(GeometryRecord r, uint v) {
	uint base = v * (r.position_stride >> 2u);
	if ((r.flags & GEOM_FLAG_COMPRESSED_READ) != 0u) {
		vec2 a = unpackUnorm2x16(ld(r.vertex_addr, base));
		vec2 b = unpackUnorm2x16(ld(r.vertex_addr, base + 1u));
		return vec4(a, b);
	}
	return vec4(uintBitsToFloat(ld(r.vertex_addr, base)), uintBitsToFloat(ld(r.vertex_addr, base + 1u)), uintBitsToFloat(ld(r.vertex_addr, base + 2u)), 1.0);
}

uint normal_stream_word(GeometryRecord r, uint v) {
	return (r.vertex_count * r.position_stride + v * r.normal_stride) >> 2u;
}

// Octahedral UNORM16x2, still in [0, 1]. Holds the normal, or with GEOM_FLAG_COMPRESSED_READ the rotation axis of
// the tangent frame.
bool fetch_normal_raw(GeometryRecord r, uint v, out vec2 r_normal) {
	r_normal = vec2(0.0);
	if ((r.flags & GEOM_FLAG_HAS_NORMAL) == 0u) {
		return false;
	}
	r_normal = unpackUnorm2x16(ld(r.vertex_addr, normal_stream_word(r, v)));
	return true;
}

// Octahedral UNORM16x2 with the binormal sign folded into y, still in [0, 1]. False if there is no tangent word
bool fetch_tangent_raw(GeometryRecord r, uint v, out vec2 r_tangent) {
	r_tangent = vec2(0.0);
	if ((r.flags & GEOM_FLAG_COMPRESSED_READ) != 0u || r.normal_stride != 8u) {
		return false;
	}
	r_tangent = unpackUnorm2x16(ld(r.vertex_addr, normal_stream_word(r, v) + 1u));
	return true;
}

// Object space position and tangent frame of a vertex.
void decode_vertex(GeometryRecord r, uint v, vec3 p_aabb_position, vec3 p_aabb_size,
		out vec3 r_position, out vec3 r_normal, out vec3 r_tangent, out vec3 r_binormal) {
	vec4 pos = fetch_pos_raw(r, v);
	r_position = pos.xyz * p_aabb_size + p_aabb_position;
	r_normal = vec3(0.0);
	r_tangent = vec3(0.0);
	r_binormal = vec3(0.0);

	vec2 normal_raw;
	if (!fetch_normal_raw(r, v, normal_raw)) {
		return;
	}
	r_normal = oct_to_vec3(normal_raw * 2.0 - 1.0);

	if ((r.flags & GEOM_FLAG_COMPRESSED_READ) != 0u) {
		// The vector above is the rotation axis of the whole frame; 
		// angle and binormal sign come from the position's w.
		float binormal_sign = pos.w > 0.5 ? 1.0 : -1.0;
		float angle = abs(pos.w * 2.0 - 1.0) * M_PI;
		vec3 axis = r_normal;
		axis_angle_to_tbn(axis, angle, r_tangent, r_binormal, r_normal);
		r_binormal *= binormal_sign;
		return;
	}

	vec2 tangent_raw;
	if (fetch_tangent_raw(r, v, tangent_raw)) {
		vec2 signed_tangent = tangent_raw * 2.0 - 1.0;
		r_tangent = oct_to_vec3(vec2(signed_tangent.x, abs(signed_tangent.y) * 2.0 - 1.0));
		r_binormal = normalize(cross(r_normal, r_tangent) * sign(signed_tangent.y));
	}
}

struct BarycentricDeriv
{
  vec3 m_lambda;
  vec3 m_ddx;
  vec3 m_ddy;
};

BarycentricDeriv CalcFullBary(vec4 pt0, vec4 pt1, vec4 pt2, vec2 pixelNdc, vec2 winSize)
{
  BarycentricDeriv ret;

  vec3 invW = 1.0 / vec3(pt0.w, pt1.w, pt2.w);

  vec2 ndc0 = pt0.xy * invW.x;
  vec2 ndc1 = pt1.xy * invW.y;
  vec2 ndc2 = pt2.xy * invW.z;

  float invDet = 1.0 / determinant(mat2(ndc2 - ndc1, ndc0 - ndc1));
  ret.m_ddx = vec3(ndc1.y - ndc2.y, ndc2.y - ndc0.y, ndc0.y - ndc1.y) * invDet * invW;
  ret.m_ddy = vec3(ndc2.x - ndc1.x, ndc0.x - ndc2.x, ndc1.x - ndc0.x) * invDet * invW;
  float ddxSum = dot(ret.m_ddx, vec3(1,1,1));
  float ddySum = dot(ret.m_ddy, vec3(1,1,1));

  vec2 deltaVec = pixelNdc - ndc0;
  float interpInvW = invW.x + deltaVec.x*ddxSum + deltaVec.y*ddySum;
  float interpW = 1.0 / interpInvW;

  ret.m_lambda.x = interpW * (invW[0] + deltaVec.x*ret.m_ddx.x + deltaVec.y*ret.m_ddy.x);
  ret.m_lambda.y = interpW * (0.0f    + deltaVec.x*ret.m_ddx.y + deltaVec.y*ret.m_ddy.y);
  ret.m_lambda.z = interpW * (0.0f    + deltaVec.x*ret.m_ddx.z + deltaVec.y*ret.m_ddy.z);

  ret.m_ddx *= (2.0f / winSize.x);
  ret.m_ddy *= (2.0f / winSize.y);
  ddxSum    *= (2.0f / winSize.x);
  ddySum    *= (2.0f / winSize.y);

  float interpW_ddx = 1.0f / (interpInvW + ddxSum);
  float interpW_ddy = 1.0f / (interpInvW + ddySum);

  ret.m_ddx = interpW_ddx * (ret.m_lambda * interpInvW + ret.m_ddx) - ret.m_lambda;
  ret.m_ddy = interpW_ddy * (ret.m_lambda * interpInvW + ret.m_ddy) - ret.m_lambda;  

  return ret;
}

float InterpolateWithoutDeriv(BarycentricDeriv deriv, float v0, float v1, float v2)
{
  vec3 mergedV = vec3(v0, v1, v2);
  float ret = dot(mergedV, deriv.m_lambda);
  return ret;
}

vec3 InterpolateWithoutDeriv(BarycentricDeriv deriv, vec3 v0, vec3 v1, vec3 v2)
{
  mat3x3 mergedV = mat3x3(v0, v1, v2);
  vec3 ret = mergedV * deriv.m_lambda;
  return ret;
}

vec4 InterpolateWithoutDeriv(BarycentricDeriv deriv, vec4 v0, vec4 v1, vec4 v2)
{
  mat3x4 mergedV = mat3x4(v0, v1, v2);
  vec4 ret = mergedV * deriv.m_lambda;
  return ret;
}

vec3 InterpolateWithDeriv(BarycentricDeriv deriv, float v0, float v1, float v2)
{
  vec3 mergedV = vec3(v0, v1, v2);
  vec3 ret;
  ret.x = dot(mergedV, deriv.m_lambda);
  ret.y = dot(mergedV, deriv.m_ddx);
  ret.z = dot(mergedV, deriv.m_ddy);
  return ret;
}

void main() {
	uint local = gl_GlobalInvocationID.x;
	if (local >= slot_counts.data[params.slot]) {
		return;
	}
	uint list_index = slot_offsets.data[params.slot] + local;

	uvec2 pixel = pixel_list.data[list_index];
	uvec2 payload = texelFetch(usampler2D(visibility_buffer, SAMPLER_NEAREST_CLAMP), ivec2(pixel), 0).xy;
	uint primitive = payload.x - 1u; // Listed pixels are never empty (payload.x != 0).
	uint group = payload.y >> 16u; // surface_submission_idx: first element of the draw group.
	uint instance_in_draw = payload.y & 0xFFFFu;
	if (group >= params.draw_record_count) {
		return;
	}

	DrawRecord draw = draw_records.data[group];
	if (draw.geometry_idx >= params.geometry_record_count) {
		return;
	}
	GeometryRecord geom = geometry_records.data[draw.geometry_idx];

	// InstanceData slot: implicit instancing gives every member its own slot, a multimesh shares the group's slot
	// and indexes its own buffer (draw.instance_addr, draw.multimesh_offset) with instance_in_draw.
	bool multimesh = (draw.flags & DRAW_FLAG_MULTIMESH) != 0u;
	uint instance_slot = multimesh ? group : group + instance_in_draw;

	uvec3 tri;
	if (!fetch_tri(geom, primitive, tri)) {
		return;
	}

	vec3 aabb_position = instances.data[instance_slot].compressed_aabb_position_pad.xyz;
	vec3 aabb_size = instances.data[instance_slot].compressed_aabb_size_pad.xyz;
	mat3x4 in_model_matrix = instances.data[instance_slot].transform;

#if defined(UV_USED) || defined(UV2_USED)
	vec4 uv_scale = instances.data[instance_slot].uv_scale;
	bool rescale_uv = uv_scale != vec4(0.0);
#endif

	vec4 instance_custom = vec4(0.0);
#if defined(COLOR_USED)
	vec4 instance_color = vec4(1.0); // Multimesh color
#endif

	mat4 inv_view_matrix = transpose(mat4(scene_data_block.data.inv_view_matrix[0],
			scene_data_block.data.inv_view_matrix[1],
			scene_data_block.data.inv_view_matrix[2],
			vec4(0.0, 0.0, 0.0, 1.0)));

	mat4 model_matrix = transpose(mat4(in_model_matrix[0],
			in_model_matrix[1],
			in_model_matrix[2],
			vec4(0.0, 0.0, 0.0, 1.0)));

#ifdef USE_DOUBLE_PRECISION
	vec3 view_precision = scene_data_block.data.inv_view_precision.xyz;
	vec3 model_precision = instances.data[instance_slot].model_precision.xyz;
#endif

	mat3 model_normal_matrix;
	if (bool(instances.data[instance_slot].flags & INSTANCE_FLAGS_NON_UNIFORM_SCALE)) {
		model_normal_matrix = transpose(inverse(mat3(model_matrix)));
	} else {
		model_normal_matrix = mat3(model_matrix);
	}

	mat4 matrix;
	mat4 read_model_matrix = model_matrix;

	if (multimesh) {
		//multimesh, instances are for it

		uint stride = multimesh_stride(draw);
		uint offset = (stride * (instance_in_draw + draw.multimesh_offset)) << 2;

		float col00 = uintBitsToFloat(ld(draw.instance_addr, offset));
		float col01 = uintBitsToFloat(ld(draw.instance_addr, offset + 1));
		float col02 = uintBitsToFloat(ld(draw.instance_addr, offset + 2));
		float col03 = uintBitsToFloat(ld(draw.instance_addr, offset + 3));
		vec4 col0 = vec4(col00, col01, col02, col03);

		float col10 = uintBitsToFloat(ld(draw.instance_addr, offset + 4));
		float col11 = uintBitsToFloat(ld(draw.instance_addr, offset + 5));
		float col12 = uintBitsToFloat(ld(draw.instance_addr, offset + 6));
		float col13 = uintBitsToFloat(ld(draw.instance_addr, offset + 7));
		vec4 col1 = vec4(col10, col11, col12, col13);

		if ((draw.flags & DRAW_FLAG_MULTIMESH_FORMAT_2D) != 0u) {

			matrix = mat4(col0, col1, vec4(0.0, 0.0, 1.0, 0.0), vec4(0.0, 0.0, 0.0, 1.0));
			offset += 2 * 4;
		} else {
			float col20 = uintBitsToFloat(ld(draw.instance_addr, offset + 8));
			float col21 = uintBitsToFloat(ld(draw.instance_addr, offset + 9));
			float col22 = uintBitsToFloat(ld(draw.instance_addr, offset + 10));
			float col23 = uintBitsToFloat(ld(draw.instance_addr, offset + 11));
			vec4 col2 = vec4(col20, col21, col22, col23);

			matrix = mat4(col0, col1, col2, vec4(0.0, 0.0, 0.0, 1.0));
			offset += 3 * 4;
		}

		if ((draw.flags & DRAW_FLAG_MULTIMESH_HAS_COLOR) != 0u) {
#ifdef COLOR_USED
			instance_color = vec4(uintBitsToFloat(ld(draw.instance_addr, offset)), uintBitsToFloat(ld(draw.instance_addr, offset + 1)), uintBitsToFloat(ld(draw.instance_addr, offset + 2)), uintBitsToFloat(ld(draw.instance_addr, offset + 3)));
#endif
			offset += 1 * 4;
		}

		if ((draw.flags & DRAW_FLAG_MULTIMESH_HAS_CUSTOM_DATA) != 0u) {
			instance_custom = vec4(uintBitsToFloat(ld(draw.instance_addr, offset)), uintBitsToFloat(ld(draw.instance_addr, offset + 1)), uintBitsToFloat(ld(draw.instance_addr, offset + 2)), uintBitsToFloat(ld(draw.instance_addr, offset + 3)));;
		}

		//transpose
		matrix = transpose(matrix);
#if !defined(USE_DOUBLE_PRECISION) || defined(MODEL_MATRIX_USED)
		// Normally we can bake the multimesh transform into the model matrix, but when using double precision
		// we avoid baking it in so we can emulate high precision.
		read_model_matrix = model_matrix * matrix;
#if !defined(USE_DOUBLE_PRECISION)
		model_matrix = read_model_matrix;
#endif
#endif
		model_normal_matrix = model_normal_matrix * mat3(matrix);
	}

	mat4 read_view_matrix = transpose(mat4(scene_data_block.data.view_matrix[0],
			scene_data_block.data.view_matrix[1],
			scene_data_block.data.view_matrix[2],
			vec4(0.0, 0.0, 0.0, 1.0)));

#ifdef USE_DOUBLE_PRECISION
	mat4 draw_modelview = read_view_matrix * model_matrix;

	// We separate the basis from the origin because the basis is fine with single point precision.
	// Then we combine the translations from the model matrix and the view matrix using emulated doubles.
	// We add the result to the vertex and ignore the final lost precision.
	vec3 model_origin = model_matrix[3].xyz;
	if (multimesh) {
		draw_modelview = draw_modelview * matrix;

		vec3 instance_origin = mat3(model_matrix) * matrix[3].xyz;
		model_origin = double_add_vec3(model_origin, model_precision, instance_origin, vec3(0.0), model_precision);
	}

	// Overwrite the translation part of modelview with improved precision.
	vec3 temp_precision; // Will be ignored.
	draw_modelview[3].xyz = double_add_vec3(model_origin, model_precision, inv_view_matrix[3].xyz, view_precision, temp_precision);
	draw_modelview[3].xyz = mat3(read_view_matrix) * draw_modelview[3].xyz;
#else
	mat4 draw_modelview = read_view_matrix * model_matrix;
#endif
	mat3 draw_modelview_normal = mat3(read_view_matrix) * model_normal_matrix;
	vec2 read_viewport_size = scene_data_block.data.viewport_size;

	// vertex_shader() takes it as a parameter in the forward shader, MAIN_CAM_INV_VIEW_MATRIX is renamed to scene_data.*.
	SceneData scene_data = scene_data_block.data;

//Intermediate fragment shader inputs, to be interpolated
vec3 vertex_interp_arr[3];
vec4 clip_position_arr[3];
#ifdef NORMAL_USED
vec3 normal_interp_arr[3];
#endif
#if defined(COLOR_USED)
vec4 color_interp_arr[3];
#endif
#ifdef UV_USED
vec2 uv_interp_arr[3];
#endif
#if defined(UV2_USED)
vec2 uv2_interp_arr[3];
#endif
#ifdef TANGENT_USED
vec3 tangent_interp_arr[3];
vec3 binormal_interp_arr[3];
#endif
#ifdef MODE_DUAL_PARABOLOID
float dp_clip_arr[3];
#endif

// Per corner decode of the vertex shader inputs, then the per-vertex part of user's vertex_shader().
for (uint i = 0u; i < 3u; i++) {

vec3 vertex_interp;
vec4 clip_position;
#ifdef NORMAL_USED
vec3 normal_interp;
#endif
#if defined(COLOR_USED)
vec4 color_interp;
#endif
#ifdef UV_USED
vec2 uv_interp;
#endif
#if defined(UV2_USED)
vec2 uv2_interp;
#endif
#ifdef TANGENT_USED
vec3 tangent_interp;
vec3 binormal_interp;
#endif
#ifdef MODE_DUAL_PARABOLOID
float dp_clip;
#endif

	vec3 vertex;
	vec3 corner_normal;
	vec3 corner_tangent;
	vec3 corner_binormal;
	decode_vertex(geom, tri[i], aabb_position, aabb_size, vertex, corner_normal, corner_tangent, corner_binormal);
#ifdef NORMAL_USED
	vec3 normal_highp = corner_normal;
#endif

#ifdef TANGENT_USED
	vec3 tangent = corner_tangent;
	vec3 binormal = corner_binormal;
#endif

#if defined(COLOR_USED)
	color_interp = fetch_color(geom, tri[i]) * instance_color;
#endif

#ifdef UV_USED
	fetch_uv(geom, tri[i], uv_interp);
	if (rescale_uv) {
		uv_interp = (uv_interp - 0.5) * uv_scale.xy;
	}
#endif

#if defined(UV2_USED)
	fetch_uv2(geom, tri[i], uv2_interp);
	if (rescale_uv) {
		uv2_interp = (uv2_interp - 0.5) * uv_scale.zw;
	}
#endif

#ifdef OVERRIDE_POSITION
	vec4 position = vec4(1.0);
#endif

	mat4 projection_matrix = scene_data_block.data.projection_matrix;

#ifdef Z_CLIP_SCALE_USED
	float z_clip_scale = 1.0;
#endif

	float roughness_highp = 1.0;

	mat4 modelview = draw_modelview;
	mat3 modelview_normal = draw_modelview_normal;

#ifdef POINT_SIZE_USED
	float point_size = 1.0;
#endif

	{
#CODE : VERTEX
	}

#ifdef NORMAL_USED
	vec3 normal = normal_highp;
#endif

	vertex = (modelview * vec4(vertex, 1.0)).xyz;

#ifdef NORMAL_USED
	normal = modelview_normal * normal;
#endif

#ifdef TANGENT_USED

	binormal = modelview_normal * binormal;
	tangent = modelview_normal * tangent;
#endif

	vertex_interp = vertex;

	// Normalize TBN vectors before interpolation, per MikkTSpace.
	// See: http://www.mikktspace.com/
#ifdef NORMAL_USED
	normal_interp = normalize(normal);
#endif

#ifdef TANGENT_USED
	tangent_interp = normalize(tangent);
	binormal_interp = normalize(binormal);
#endif

#ifdef MODE_DUAL_PARABOLOID

	vertex_interp.z *= scene_data_block.data.dual_paraboloid_side;

	dp_clip = vertex_interp.z; //this attempts to avoid noise caused by objects sent to the other parabolloid side due to bias

	//for dual paraboloid shadow mapping, this is the fastest but least correct way, as it curves straight edges

	vec3 vtx = vertex_interp;
	float distance = length(vtx);
	vtx = normalize(vtx);
	vtx.xy /= 1.0 - vtx.z;
	vtx.z = (distance / scene_data_block.data.z_far);
	vtx.z = vtx.z * 2.0 - 1.0;
	vertex_interp = vtx;

#endif

#ifdef OVERRIDE_POSITION
	clip_position = position;
#else
	clip_position = projection_matrix * vec4(vertex_interp, 1.0);
#endif

#ifdef MODE_RENDER_DEPTH
	if (bool(scene_data_block.data.flags & SCENE_DATA_FLAGS_USE_PANCAKE_SHADOWS)) {
		if (clip_position.z >= 0.9999) {
			clip_position.z = 0.9999;
		}
	}
#endif

#ifdef Z_CLIP_SCALE_USED
	if (!bool(scene_data_block.data.flags & SCENE_DATA_FLAGS_IN_SHADOW_PASS)) {
		clip_position.z = mix(clip_position.w, clip_position.z, z_clip_scale);
	}
#endif

	{
		vertex_interp_arr[i] = vertex_interp;
		clip_position_arr[i] = clip_position;
		#ifdef NORMAL_USED
		normal_interp_arr[i] = normal_interp;
		#endif
		#if defined(COLOR_USED)
		color_interp_arr[i] = color_interp;
		#endif
		#ifdef UV_USED
		uv_interp_arr[i] = uv_interp;
		#endif
		#if defined(UV2_USED)
		uv2_interp_arr[i] = uv2_interp;
		#endif
		#ifdef TANGENT_USED
		tangent_interp_arr[i] = tangent_interp;
		binormal_interp_arr[i] = binormal_interp;
		#endif
		#ifdef MODE_DUAL_PARABOLOID
		dp_clip_arr[i] = dp_clip;
		#endif
	}
}

	vec2 pixel_ndc = (vec2(pixel) + 0.5) * scene_data_block.data.screen_pixel_size * 2.0 - 1.0;
	BarycentricDeriv barycentrics = CalcFullBary(clip_position_arr[0], clip_position_arr[1], clip_position_arr[2], pixel_ndc, 1.0 / scene_data_block.data.screen_pixel_size);

	vec3 vertex_interp = InterpolateWithoutDeriv(barycentrics, vertex_interp_arr[0], vertex_interp_arr[1], vertex_interp_arr[2]);
	#ifdef NORMAL_USED
	vec3 normal_interp = InterpolateWithoutDeriv(barycentrics, normal_interp_arr[0], normal_interp_arr[1], normal_interp_arr[2]);
	#endif
	#if defined(COLOR_USED)
	vec4 color_interp = InterpolateWithoutDeriv(barycentrics, color_interp_arr[0], color_interp_arr[1], color_interp_arr[2]);;
	#endif
	#ifdef UV_USED
	vec3 uv_interp_x = InterpolateWithDeriv(barycentrics, uv_interp_arr[0].x, uv_interp_arr[1].x, uv_interp_arr[2].x);
	vec3 uv_interp_y = InterpolateWithDeriv(barycentrics, uv_interp_arr[0].y, uv_interp_arr[1].y, uv_interp_arr[2].y);
	vec2 uv_interp = vec2(uv_interp_x.x, uv_interp_y.x);
	#endif
	#if defined(UV2_USED)
	vec3 uv2_interp_x = InterpolateWithDeriv(barycentrics, uv2_interp_arr[0].x, uv2_interp_arr[1].x, uv2_interp_arr[2].x);
	vec3 uv2_interp_y = InterpolateWithDeriv(barycentrics, uv2_interp_arr[0].y, uv2_interp_arr[1].y, uv2_interp_arr[2].y);
	vec2 uv2_interp = vec2(uv2_interp_x.x, uv2_interp_y.x);
	#endif
	#ifdef TANGENT_USED
	vec3 tangent_interp = InterpolateWithoutDeriv(barycentrics, tangent_interp_arr[0], tangent_interp_arr[1], tangent_interp_arr[2]);
	vec3 binormal_interp = InterpolateWithoutDeriv(barycentrics, binormal_interp_arr[0], binormal_interp_arr[1], binormal_interp_arr[2]);
	#endif
	#ifdef MODE_DUAL_PARABOLOID
	float dp_clip = InterpolateWithoutDeriv(barycentrics, dp_clip_arr[0], dp_clip_arr[1], dp_clip_arr[2]);;
	#endif

	//TODO: material evaluation (set 3), lighting and the output image.
	float normalizedSlotIdx = float(params.slot) / float(params.slot_count);
	imageStore(color_output, ivec2(pixel), vec4(normalizedSlotIdx, normalizedSlotIdx, normalizedSlotIdx, 1.0));
}

