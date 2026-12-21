#[compute]

#version 450

#VERSION_DEFINES

// Deferred shading, two passes built from this file (see DeferredShader):
// - DEFERRED_PASS_TEXTURING: dispatched once per material slot (indirect, args from the sort pass), one thread per
//   pixel of the slot's range in the pixel list. Runs the material (vertex() on the 3 corners, interpolation,
//   fragment()) and writes the G-buffer, plus the colour the lighting adds onto into color_output.
// - DEFERRED_PASS_LIGHTING: dispatched once per lighting slot, i.e. per shader (indirect), one thread per pixel of the
//   slot's range in the pixel list, which by then holds only the shaded pixels, rebinned by lighting slot.
//   Adds the lighting onto color_output.
//
// The G-buffer is the only contract between the two passes (screen space effects will run in between):
//   albedo   (29, rgba16f):     rgb = albedo, a = 1.0 shaded / 0.0 unshaded or empty (not read by the lighting pass).
//   normal   (30, rgba8):       rgb = encode24(view space shading normal) * 0.5 + 0.5, a = ao_light_affect (before SSAO).
//   orm      (31, rgba8):       ao (material AO, before SSAO), roughness, metallic, specular.
//   extended (32, rgba32ui):    rare per-material lighting params, bit packed, written and read only for the pixels whose
//                               flags have one of DEFERRED_FLAG_EXTENDED_MASK (never cleared), see
//                               deferred_extended_params_store() / deferred_extended_params_load():
//                                 .x: rim, rim_tint, clearcoat, clearcoat_roughness (unorm8 each, low to high byte)
//                                 .y: backlight rgb (unorm8 each), anisotropy (snorm8, high byte)
//                                 .z: tangent (octahedral 2x unorm10), bent normal oct.x (unorm10), 2 bits free
//                                 .w: binormal (octahedral 2x unorm10), bent normal oct.y (unorm10), 2 bits free
//                               (tangent/binormal: view space anisotropy frame, bent normal: view space)
//   flags    (33, r32ui):       DEFERRED_FLAG_* word, 0 = not written (empty).
//   depth    (34, depth buffer of the visibility pass): the lighting pass reconstructs the view space position from it
//                               (and the geometric normal for DEFERRED_FLAG_NORMAL_MAP pixels).
//   color_output (28):          unshaded: final colour; shaded: emission (exposure normalized) and the final alpha.
// Empty pixels: flags 0, the rest as cleared (all zero), color_output is not touched for them.
//
// Flag word (one channel so that a later classification pass can bin pixels by it):
//   bit 0      SHADED                     lit by the lighting pass (DEFERRED_FLAG_SHADED, in deferred_records_inc.glsl)
//   bit 1      UNSHADED                   color_output already holds the final colour
//   bits 2-3   DIFFUSE_*                  diffuse render mode (lambert, lambert_wrap, burley, toon)
//   bits 4-5   SPECULAR_*                 specular render mode (schlick_ggx, toon, disabled)
//   bit 6      SHADOWS_DISABLED           render modes
//   bit 7      AMBIENT_LIGHT_DISABLED
//   bit 8      SPECULAR_OCCLUSION_DISABLED
//   bit 9      NORMAL_MAP                 shading normal != geometric normal (geometric normal reconstructed from depth)
//   bits 10-14 RIM, CLEARCOAT, ANISOTROPY, BACKLIGHT, BENT_NORMAL: the material uses them, their params are in extended
//   bits 15-31 free (0)

#if defined(DEFERRED_PASS_TEXTURING)
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference_uvec2 : require
#endif

#define DEFERRED_SHADING_PASS

#include "../half_inc.glsl"
#include "deferred_records_inc.glsl"
#include "scene_vs_deferred_clustered_inc.glsl"

#define DEFERRED_FLAG_UNSHADED (1u << 1)
#define DEFERRED_FLAG_DIFFUSE_MASK (3u << 2)
#define DEFERRED_FLAG_DIFFUSE_LAMBERT (0u << 2)
#define DEFERRED_FLAG_DIFFUSE_LAMBERT_WRAP (1u << 2)
#define DEFERRED_FLAG_DIFFUSE_BURLEY (2u << 2)
#define DEFERRED_FLAG_DIFFUSE_TOON (3u << 2)
#define DEFERRED_FLAG_SPECULAR_MASK (3u << 4)
#define DEFERRED_FLAG_SPECULAR_SCHLICK_GGX (0u << 4)
#define DEFERRED_FLAG_SPECULAR_TOON (1u << 4)
#define DEFERRED_FLAG_SPECULAR_DISABLED (2u << 4)
#define DEFERRED_FLAG_SHADOWS_DISABLED (1u << 6)
#define DEFERRED_FLAG_AMBIENT_LIGHT_DISABLED (1u << 7)
#define DEFERRED_FLAG_SPECULAR_OCCLUSION_DISABLED (1u << 8)
#define DEFERRED_FLAG_NORMAL_MAP (1u << 9)
#define DEFERRED_FLAG_RIM (1u << 10)
#define DEFERRED_FLAG_CLEARCOAT (1u << 11)
#define DEFERRED_FLAG_ANISOTROPY (1u << 12)
#define DEFERRED_FLAG_BACKLIGHT (1u << 13)
#define DEFERRED_FLAG_BENT_NORMAL (1u << 14)
#define DEFERRED_FLAG_EXTENDED_MASK (DEFERRED_FLAG_RIM | DEFERRED_FLAG_CLEARCOAT | DEFERRED_FLAG_ANISOTROPY | DEFERRED_FLAG_BACKLIGHT | DEFERRED_FLAG_BENT_NORMAL)

// DEFERRED_LOCAL_SIZE == DeferredShadingPreprocessor::RECONSTRUCT_LOCAL_SIZE (the sort pass computes the dispatch args with it).
layout(local_size_x = DEFERRED_LOCAL_SIZE, local_size_y = 1, local_size_z = 1) in;

#if defined(DEFERRED_PASS_LIGHTING)

layout(push_constant, std430) uniform Params {
	uint lighting_slot;
	uint pad1;
	uint pad2;
	uint pad3;
}
params;

// The lighting features (DIFFUSE_*, SPECULAR_*, SHADOWS_DISABLED, AMBIENT_LIGHT_DISABLED, SPECULAR_OCCLUSION_DISABLED,
// NORMAL_MAP_USED, BENT_NORMAL_MAP_USED, LIGHT_RIM_USED, LIGHT_CLEARCOAT_USED, LIGHT_ANISOTROPY_USED, LIGHT_BACKLIGHT_USED)
// come from the lighting pass permutation (to be dispatched per feature set), as in the forward shader.
#if !defined(SPECULAR_DISABLED) && !defined(SPECULAR_SCHLICK_GGX) && !defined(SPECULAR_TOON)
#define SPECULAR_SCHLICK_GGX
#endif

#include "scene_vs_deferred_clustered_lights_inc.glsl"

#else // DEFERRED_PASS_TEXTURING

#define SHADER_IS_SRGB false
#define SHADER_SPACE_FAR 0.0
#define OUTPUT_IS_MULTIVIEW false

#define inv_projection_matrix scene_data.inv_projection_matrix

layout(push_constant, std430) uniform Params {
	uint slot; // Material slot of this dispatch.
	uint draw_record_count;
	uint geometry_record_count;
	uint slot_count;
	uint lighting_tile_count; // Light cluster tiles on screen, the stride of lighting_tile_counts.
	uint lighting_tile_shift; // log2 of the cluster tile size in pixels.
	uint lighting_tiles_x; // Cluster tiles per row.
	uint pad0;
}
params;

// DISCARD in the material is resolved by the visibility pass
#define discard

#endif

/* Set 1 (render pass), deferred-only bindings, see RenderVsDeferredClustered::_setup_deferred_shading_uniform_set() */

layout(set = 1, binding = 22) uniform utexture2D visibility_buffer;

#if defined(DEFERRED_PASS_TEXTURING)
layout(set = 1, binding = 23, std430) restrict readonly buffer SlotCounts {
	uint data[];
}
slot_counts;

layout(set = 1, binding = 24, std430) restrict readonly buffer SlotOffsets {
	uint data[];
}
slot_offsets;
#endif

layout(set = 1, binding = 25, std430) restrict readonly buffer PixelList {
	uvec2 data[];
}
pixel_list;

layout(set = 1, binding = 26, std430) restrict readonly buffer DrawRecords {
	DrawRecord data[];
}
draw_records;

#if defined(DEFERRED_PASS_TEXTURING)
layout(set = 1, binding = 27, std430) restrict readonly buffer GeometryRecords {
	GeometryRecord data[];
}
geometry_records;
#endif

layout(rgba16f, set = 1, binding = 28) uniform image2D color_output;

#if defined(DEFERRED_PASS_TEXTURING)
layout(rgba16f, set = 1, binding = 29) uniform restrict writeonly image2D albedo_output;
layout(rgba8, set = 1, binding = 30) uniform restrict writeonly image2D normal_output;
layout(rgba8, set = 1, binding = 31) uniform restrict writeonly image2D orm_output;
layout(rgba32ui, set = 1, binding = 32) uniform restrict writeonly uimage2D extended_output;
layout(r32ui, set = 1, binding = 33) uniform restrict writeonly uimage2D flags_output;
// Shaded pixels per (lighting slot, light cluster tile), the input of the lighting pixel sort.
layout(set = 1, binding = 37, std430) restrict buffer LightingTileCounts {
	uint data[];
}
lighting_tile_counts;
#else
layout(rgba16f, set = 1, binding = 29) uniform restrict readonly image2D albedo_gbuffer;
layout(rgba8, set = 1, binding = 30) uniform restrict readonly image2D normal_gbuffer;
layout(rgba8, set = 1, binding = 31) uniform restrict readonly image2D orm_gbuffer;
layout(rgba32ui, set = 1, binding = 32) uniform restrict readonly uimage2D extended_gbuffer;
layout(r32ui, set = 1, binding = 33) uniform restrict readonly uimage2D flags_gbuffer;
layout(set = 1, binding = 34) uniform texture2D depth_gbuffer;
layout(set = 1, binding = 35, std430) restrict readonly buffer LightingSlotCounts {
	uint data[];
}
lighting_slot_counts;
layout(set = 1, binding = 36, std430) restrict readonly buffer LightingSlotOffsets {
	uint data[];
}
lighting_slot_offsets;
#endif

// Rare per-material lighting params
struct DeferredExtendedParams {
	float rim;
	float rim_tint;
	float clearcoat;
	float clearcoat_roughness;
	float anisotropy;
	vec3 tangent;
	vec3 binormal;
	vec3 backlight;
	vec3 bent_normal;
};

// Octahedral 2x unorm10 (direction only).
uint deferred_pack_oct10(vec3 p_v) {
	uvec2 q = uvec2(round(vec3_to_oct(dot(p_v, p_v) > 0.0 ? p_v : vec3(0.0, 0.0, 1.0)) * 1023.0));
	return q.x | (q.y << 10u);
}

vec3 deferred_unpack_oct10(uint p_x, uint p_y) {
	return oct_to_vec3(vec2(p_x & 0x3FFu, p_y & 0x3FFu) / 1023.0 * 2.0 - 1.0);
}

/////////////////////// TEXTURING (MATERIAL) PASS //////////////////////////////

#if defined(DEFERRED_PASS_TEXTURING)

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

vec3 encode24(vec3 v) {
	// Unsigned normal (handles most symmetry)
	vec3 vNormalUns = abs(v);
	// Get the major axis for our collapsed cubemap lookup
	float maxNAbs = max(vNormalUns.z, max(vNormalUns.x, vNormalUns.y));
	// Get the collapsed cubemap texture coordinates
	vec2 vTexCoord = vNormalUns.z < maxNAbs ? (vNormalUns.y < maxNAbs ? vNormalUns.yz : vNormalUns.xz) : vNormalUns.xy;
	vTexCoord /= maxNAbs;
	vTexCoord = vTexCoord.x < vTexCoord.y ? vTexCoord.yx : vTexCoord.xy;
	// Stretch:
	vTexCoord.y /= vTexCoord.x;
	float fFittingScale = texture(sampler2D(best_fit_normal_texture, SAMPLER_NEAREST_CLAMP), vTexCoord).r;
	// Make vector touch unit cube
	vec3 result = v / maxNAbs;
	// scale the normal to get the best fit
	result *= fFittingScale;
	return result;
}

// Packs the extended G-buffer
void deferred_extended_params_store(ivec2 p_pixel, DeferredExtendedParams p_params) {
	uint bent_normal = deferred_pack_oct10(p_params.bent_normal);
	uvec4 packed;
	packed.x = packUnorm4x8(vec4(p_params.rim, p_params.rim_tint, p_params.clearcoat, p_params.clearcoat_roughness));
	packed.y = (packUnorm4x8(vec4(p_params.backlight, 0.0)) & 0xFFFFFFu) | (packSnorm4x8(vec4(p_params.anisotropy)) << 24u);
	packed.z = deferred_pack_oct10(p_params.tangent) | ((bent_normal & 0x3FFu) << 20u);
	packed.w = deferred_pack_oct10(p_params.binormal) | ((bent_normal >> 10u) << 20u);
	imageStore(extended_output, p_pixel, packed);
}

void main() {
	uint local = gl_GlobalInvocationID.x;
	if (local >= slot_counts.data[params.slot]) {
		return;
	}
	uint list_index = slot_offsets.data[params.slot] + local;

	uvec2 pixel = pixel_list.data[list_index];
	uvec2 payload = texelFetch(usampler2D(visibility_buffer, SAMPLER_NEAREST_CLAMP), ivec2(pixel), 0).xy;
	uint primitive = (payload.x >> 1u) - 1u; // Listed pixels are never empty (payload.x != 0).
	bool front_facing = (payload.x & 1u) != 0u; // gl_FrontFacing of the pixel's primitive in the visibility pass.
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
			instance_custom = vec4(uintBitsToFloat(ld(draw.instance_addr, offset)), uintBitsToFloat(ld(draw.instance_addr, offset + 1)), uintBitsToFloat(ld(draw.instance_addr, offset + 2)), uintBitsToFloat(ld(draw.instance_addr, offset + 3)));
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

	//VERTEX SHADER RUN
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

	vec2 pixel_center = vec2(pixel) + 0.5;
	vec2 pixel_ndc = pixel_center * scene_data_block.data.screen_pixel_size * 2.0 - 1.0;
	BarycentricDeriv barycentrics = CalcFullBary(clip_position_arr[0], clip_position_arr[1], clip_position_arr[2], pixel_ndc, 1.0 / scene_data_block.data.screen_pixel_size);

	//Interpolated fragment shader inputs
	vec3 vertex_interp = InterpolateWithoutDeriv(barycentrics, vertex_interp_arr[0], vertex_interp_arr[1], vertex_interp_arr[2]);
	vec4 clip_position = InterpolateWithoutDeriv(barycentrics, clip_position_arr[0], clip_position_arr[1], clip_position_arr[2]);
	vec4 frag_coord = vec4(pixel_center, clip_position.z / clip_position.w, 1.0 / clip_position.w);
	#ifdef NORMAL_USED
	vec3 normal_interp = InterpolateWithoutDeriv(barycentrics, normal_interp_arr[0], normal_interp_arr[1], normal_interp_arr[2]);
	#endif
	#if defined(COLOR_USED)
	vec4 color_interp = InterpolateWithoutDeriv(barycentrics, color_interp_arr[0], color_interp_arr[1], color_interp_arr[2]);
	#endif
	#ifdef UV_USED
	vec3 uv_interp_x = InterpolateWithDeriv(barycentrics, uv_interp_arr[0].x, uv_interp_arr[1].x, uv_interp_arr[2].x);
	vec3 uv_interp_y = InterpolateWithDeriv(barycentrics, uv_interp_arr[0].y, uv_interp_arr[1].y, uv_interp_arr[2].y);
	vec2 uv_interp = vec2(uv_interp_x.x, uv_interp_y.x);
	// Per-pixel UV derivative, to be used by user shaders
	vec2 uv_dx = vec2(uv_interp_x.y, uv_interp_y.y);
	vec2 uv_dy = vec2(uv_interp_x.z, uv_interp_y.z);
	#endif
	#if defined(UV2_USED)
	vec3 uv2_interp_x = InterpolateWithDeriv(barycentrics, uv2_interp_arr[0].x, uv2_interp_arr[1].x, uv2_interp_arr[2].x);
	vec3 uv2_interp_y = InterpolateWithDeriv(barycentrics, uv2_interp_arr[0].y, uv2_interp_arr[1].y, uv2_interp_arr[2].y);
	vec2 uv2_interp = vec2(uv2_interp_x.x, uv2_interp_y.x);
	vec2 uv2_dx = vec2(uv2_interp_x.y, uv2_interp_y.y);
	vec2 uv2_dy = vec2(uv2_interp_x.z, uv2_interp_y.z);
	#endif
	#ifdef TANGENT_USED
	vec3 tangent_interp = InterpolateWithoutDeriv(barycentrics, tangent_interp_arr[0], tangent_interp_arr[1], tangent_interp_arr[2]);
	vec3 binormal_interp = InterpolateWithoutDeriv(barycentrics, binormal_interp_arr[0], binormal_interp_arr[1], binormal_interp_arr[2]);
	#endif
	#ifdef MODE_DUAL_PARABOLOID
	float dp_clip = InterpolateWithoutDeriv(barycentrics, dp_clip_arr[0], dp_clip_arr[1], dp_clip_arr[2]);
	#endif

	#ifdef MODE_DUAL_PARABOLOID
		if (dp_clip > 0.0) {
			return;
		}
	#endif

	//FRAGMENT SHADER RUN
	{
		{
			uint instance_index = instance_slot;

			//lay out everything, whatever is unused is optimized away anyway
			vec3 vertex = vertex_interp;
			vec3 eye_offset = vec3(0.0, 0.0, 0.0);
			vec3 view_highp = -normalize(vertex_interp);
			vec3 albedo_highp = vec3(1.0);
			vec3 backlight = vec3(0.0);
			// Not supported by this renderer (no SSS/transmittance), kept so user shaders writing them still compile.
			vec4 transmittance_color = vec4(0.0, 0.0, 0.0, 1.0);
			float transmittance_depth = 0.0;
			float transmittance_boost = 0.0;
			float sss_strength = 0.0;
			float metallic_highp = 0.0;
			float specular = 0.5;
			vec3 emission = vec3(0.0);
			float roughness_highp = 1.0;
			float rim = 0.0;
			float rim_tint = 0.0;
			float clearcoat = 0.0;
			float clearcoat_roughness = 0.0;
			float anisotropy = 0.0;
			vec2 anisotropy_flow = vec2(1.0, 0.0);
			vec3 energy_compensation = vec3(1.0);

			float ao = 1.0;
			float ao_light_affect = 0.0;

			float alpha_highp = float(instances.data[instance_index].flags >> INSTANCE_FLAGS_FADE_SHIFT) / float(255.0);

		#ifdef TANGENT_USED
			vec3 binormal = binormal_interp;
			vec3 tangent = tangent_interp;
		#else
			vec3 binormal = vec3(0.0);
			vec3 tangent = vec3(0.0);
		#endif

		#ifdef NORMAL_USED
			vec3 normal_highp = normal_interp;
		#if defined(DO_SIDE_CHECK)
			if (!front_facing) {
				normal_highp = -normal_highp;
			}
		#endif // DO_SIDE_CHECK
		#endif // NORMAL_USED

		#ifdef UV_USED
			vec2 uv = uv_interp;
		#endif

		#if defined(UV2_USED)
			vec2 uv2 = uv2_interp;
		#endif

		#if defined(COLOR_USED)
			vec4 color = color_interp;
		#endif

		#if defined(NORMAL_MAP_USED)

			vec3 normal_map = vec3(0.5);
		#endif

		#if defined(BENT_NORMAL_MAP_USED)
			vec3 bent_normal_vector = vec3(0.5);
			vec3 bent_normal_map = vec3(0.5);
		#endif

			float normal_map_depth = 1.0;

			vec2 screen_uv = frag_coord.xy * scene_data.screen_pixel_size;

		#ifdef ALPHA_SCISSOR_USED
			float alpha_scissor_threshold = 1.0;
		#endif // ALPHA_SCISSOR_USED

		#ifdef ALPHA_HASH_USED
			float alpha_hash_scale = 1.0;
		#endif // ALPHA_HASH_USED

		#ifdef ALPHA_ANTIALIASING_EDGE_USED
			float alpha_antialiasing_edge = 0.0;
			vec2 alpha_texture_coordinate = vec2(0.0, 0.0);
		#endif // ALPHA_ANTIALIASING_EDGE_USED
			mat4 read_model_matrix = transpose(mat4(in_model_matrix[0],
					in_model_matrix[1],
					in_model_matrix[2],
					vec4(0.0, 0.0, 0.0, 1.0)));

		//TODO: decide point/line rendering fate
		// #ifdef POINT_COORD_USED
		// #ifdef POINT_SIZE_USED
		// 	vec2 point_coord = gl_PointCoord;
		// #else // !POINT_SIZE_USED
		// 	vec2 point_coord = vec2(0.5);
		// #endif
		// #endif

			{
#CODE : FRAGMENT
			}

			float roughness = roughness_highp;
			float metallic = metallic_highp;
			vec3 albedo = albedo_highp;
			float alpha = alpha_highp;
		#ifdef NORMAL_USED
			vec3 normal = normal_highp;
		#endif

		#ifdef NORMAL_USED
			vec3 geo_normal = normalize(normal);
		#endif // NORMAL_USED

		#ifndef USE_SHADOW_TO_OPACITY


		// If we are not edge antialiasing, we need to remove the output alpha channel from scissor and hash
		#if (defined(ALPHA_SCISSOR_USED) || defined(ALPHA_HASH_USED)) && !defined(ALPHA_ANTIALIASING_EDGE_USED)
			alpha = 1.0;
		#endif

		#ifdef ALPHA_ANTIALIASING_EDGE_USED
			// TODO: currently unsupported: requires derivatives (compute_alpha_antialiasing_edge() uses fwidth(alpha) and
			// dFdx/dFdy(alpha_texture_coordinate)), the material's alpha is output as is.
		#endif // ALPHA_ANTIALIASING_EDGE_USED

		#endif // !USE_SHADOW_TO_OPACITY

		#if defined(NORMAL_MAP_USED)
			normal_map.xy = normal_map.xy * 2.0 - 1.0;
			normal_map.z = sqrt(max(0.0, 1.0 - dot(normal_map.xy, normal_map.xy))); //always ignore Z, as it can be RG packed, Z may be pos/neg, etc.

			// Tangent-space transformation is performed using unnormalized TBN vectors, per MikkTSpace.
			// See: http://www.mikktspace.com/
			normal = normalize(mix(normal, tangent * normal_map.x + binormal * normal_map.y + normal * normal_map.z, normal_map_depth));
		#elif defined(NORMAL_USED)
			normal = geo_normal;
		#endif // NORMAL_MAP_USED

		#ifdef BENT_NORMAL_MAP_USED
			bent_normal_map.xy = bent_normal_map.xy * 2.0 - 1.0;
			bent_normal_map.z = sqrt(max(0.0, 1.0 - dot(bent_normal_map.xy, bent_normal_map.xy)));

			bent_normal_vector = normalize(tangent * bent_normal_map.x + binormal * bent_normal_map.y + normal * bent_normal_map.z);
		#endif

		#ifdef LIGHT_ANISOTROPY_USED

			if (anisotropy > 0.01) {
				mat3 rot = mat3(normalize(tangent), normalize(binormal), normal);
				// Make local to space.
				tangent = normalize(rot * vec3(anisotropy_flow.x, anisotropy_flow.y, 0.0));
				binormal = normalize(rot * vec3(-anisotropy_flow.y, anisotropy_flow.x, 0.0));
			}

		#endif

		#ifdef NORMAL_USED
			if (bool(scene_data.flags & SCENE_DATA_FLAGS_USE_ROUGHNESS_LIMITER)) {
				// TODO: currently unsupported: requires derivatives of (potentially) user-provided data
			// 	//https://www.jp.square-enix.com/tech/library/pdf/ImprovedGeometricSpecularAA.pdf
			// 	float roughness2 = roughness * roughness;
			// 	vec3 dndu = dFdx(normal), dndv = dFdy(normal);
			// 	float variance = scene_data.roughness_limiter_amount * (dot(dndu, dndu) + dot(dndv, dndv));
			// 	float kernelRoughness2 = min(2.0 * variance, scene_data.roughness_limiter_limit); //limit effect
			// 	float filteredRoughness2 = min(1.0, roughness2 + kernelRoughness2);
			// 	roughness = sqrt(filteredRoughness2);

			// 	// Reject very small roughness values. Lack of precision can collapse
			// 	// roughness^4 to 0 in GGX specular equations and cause divisions by zero.
			// 	if (roughness < 0.00000001) {
			// 		roughness = 0.0;
			// 	}
			}
		#endif

		#ifndef MODE_UNSHADED
			emission *= scene_data.emissive_exposure_normalization;
		#endif

			alpha *= scene_data.pass_alpha_multiplier;

		#ifdef USE_SHADOW_TO_OPACITY
			// TODO: currently unsupported: shadow_to_opacity needs the light attenuation and the ambient light (lighting pass)
			// and its alpha scissor needs the material's threshold there, the G-buffer has no room for them.
		#endif // USE_SHADOW_TO_OPACITY

		#ifdef MODE_UNSHADED
			uint lighting_flags = DEFERRED_FLAG_UNSHADED;
		#else
			uint lighting_flags = DEFERRED_FLAG_SHADED;
		#if defined(DIFFUSE_LAMBERT_WRAP)
			lighting_flags |= DEFERRED_FLAG_DIFFUSE_LAMBERT_WRAP;
		#elif defined(DIFFUSE_TOON)
			lighting_flags |= DEFERRED_FLAG_DIFFUSE_TOON;
		#elif defined(DIFFUSE_BURLEY)
			lighting_flags |= DEFERRED_FLAG_DIFFUSE_BURLEY;
		#endif
		#if defined(SPECULAR_TOON)
			lighting_flags |= DEFERRED_FLAG_SPECULAR_TOON;
		#elif defined(SPECULAR_DISABLED)
			lighting_flags |= DEFERRED_FLAG_SPECULAR_DISABLED;
		#endif
		#ifdef SHADOWS_DISABLED
			lighting_flags |= DEFERRED_FLAG_SHADOWS_DISABLED;
		#endif
		#ifdef AMBIENT_LIGHT_DISABLED
			lighting_flags |= DEFERRED_FLAG_AMBIENT_LIGHT_DISABLED;
		#endif
		#ifdef SPECULAR_OCCLUSION_DISABLED
			lighting_flags |= DEFERRED_FLAG_SPECULAR_OCCLUSION_DISABLED;
		#endif
		#ifdef NORMAL_MAP_USED
			lighting_flags |= DEFERRED_FLAG_NORMAL_MAP;
		#endif
		#ifdef LIGHT_RIM_USED
			lighting_flags |= DEFERRED_FLAG_RIM;
		#endif
		#ifdef LIGHT_CLEARCOAT_USED
			lighting_flags |= DEFERRED_FLAG_CLEARCOAT;
		#endif
		#ifdef LIGHT_ANISOTROPY_USED
			lighting_flags |= DEFERRED_FLAG_ANISOTROPY;
		#endif
		#ifdef LIGHT_BACKLIGHT_USED
			lighting_flags |= DEFERRED_FLAG_BACKLIGHT;
		#endif
		#ifdef BENT_NORMAL_MAP_USED
			lighting_flags |= DEFERRED_FLAG_BENT_NORMAL;
		#endif
		#endif // MODE_UNSHADED

		//TODO: when shading correctness is validated, consider compressing the written G-buffer
		#ifdef MODE_UNSHADED
			imageStore(color_output, ivec2(pixel), vec4(albedo, alpha));
			imageStore(albedo_output, ivec2(pixel), vec4(0.0)); // use albedo_out.w to test for unshaded.  #106230
			imageStore(orm_output, ivec2(pixel), vec4(0.0, 0.0, 0.0, 0.0));
			imageStore(normal_output, ivec2(pixel), vec4(encode24(normal) * 0.5 + 0.5, 0.0));
		#else // MODE_UNSHADED
			imageStore(color_output, ivec2(pixel), vec4(emission, alpha)); // The lighting pass adds onto it.
			imageStore(albedo_output, ivec2(pixel), vec4(albedo, 1.0));
			imageStore(orm_output, ivec2(pixel), vec4(ao, roughness, metallic, specular));
			imageStore(normal_output, ivec2(pixel), vec4(encode24(normal) * 0.5 + 0.5, ao_light_affect));

		#if defined(LIGHT_RIM_USED) || defined(LIGHT_CLEARCOAT_USED) || defined(LIGHT_ANISOTROPY_USED) || defined(LIGHT_BACKLIGHT_USED) || defined(BENT_NORMAL_MAP_USED)
			DeferredExtendedParams extended;
			extended.rim = rim;
			extended.rim_tint = rim_tint;
			extended.clearcoat = clearcoat;
			extended.clearcoat_roughness = clearcoat_roughness;
			extended.anisotropy = anisotropy;
			extended.tangent = tangent;
			extended.binormal = binormal;
			extended.backlight = backlight;
		#ifdef BENT_NORMAL_MAP_USED
			extended.bent_normal = bent_normal_vector;
		#else
			extended.bent_normal = normal;
		#endif
			deferred_extended_params_store(ivec2(pixel), extended);
		#endif
		#endif //MODE_UNSHADED

			imageStore(flags_output, ivec2(pixel), uvec4(lighting_flags));

		#ifndef MODE_UNSHADED
			// Must match the predicate of the lighting pixel sort (DEFERRED_FLAG_SHADED).
			uvec2 tile = pixel >> params.lighting_tile_shift;
			atomicAdd(lighting_tile_counts.data[draw.lighting_slot * params.lighting_tile_count + tile.y * params.lighting_tiles_x + tile.x], 1u);
		#endif
		}
	}
}

#endif // DEFERRED_PASS_TEXTURING

/////////////////////// LIGHTING PASS //////////////////////////////

#if defined(DEFERRED_PASS_LIGHTING)

void cluster_get_item_range(uint p_offset, out uint item_min, out uint item_max, out uint item_from, out uint item_to) {
	uint item_min_max = cluster_buffer.data[p_offset];
	item_min = item_min_max & 0xFFFFu;
	item_max = item_min_max >> 16;

	item_from = item_min >> 5;
	item_to = (item_max == 0) ? 0 : ((item_max - 1) >> 5) + 1; //side effect of how it is stored, as item_max 0 means no elements
}

uint cluster_get_range_clip_mask(uint i, uint z_min, uint z_max) {
	int local_min = clamp(int(z_min) - int(i) * 32, 0, 31);
	int mask_width = min(int(z_max) - int(z_min), 32 - local_min);
	return bitfieldInsert(uint(0), uint(0xFFFFFFFF), local_min, mask_width);
}

// The only access to the extended G-buffer, the counterpart of deferred_extended_params_store().
DeferredExtendedParams deferred_extended_params_load(ivec2 p_pixel) {
	DeferredExtendedParams params;
	params.rim = 0.0;
	params.rim_tint = 0.0;
	params.clearcoat = 0.0;
	params.clearcoat_roughness = 0.0;
	params.anisotropy = 0.0;
	params.tangent = vec3(1.0, 0.0, 0.0);
	params.binormal = vec3(0.0, 1.0, 0.0);
	params.backlight = vec3(0.0);
	params.bent_normal = vec3(0.0, 0.0, 1.0);
#if defined(LIGHT_RIM_USED) || defined(LIGHT_CLEARCOAT_USED) || defined(LIGHT_ANISOTROPY_USED) || defined(LIGHT_BACKLIGHT_USED) || defined(BENT_NORMAL_MAP_USED)
	uvec4 packed = imageLoad(extended_gbuffer, p_pixel);
	vec4 rim_clearcoat = unpackUnorm4x8(packed.x);
	params.rim = rim_clearcoat.x;
	params.rim_tint = rim_clearcoat.y;
	params.clearcoat = rim_clearcoat.z;
	params.clearcoat_roughness = rim_clearcoat.w;
	params.backlight = unpackUnorm4x8(packed.y).rgb;
	params.anisotropy = unpackSnorm4x8(packed.y >> 24u).x;
	params.tangent = deferred_unpack_oct10(packed.z, packed.z >> 10u);
	params.binormal = deferred_unpack_oct10(packed.w, packed.w >> 10u);
	params.bent_normal = deferred_unpack_oct10(packed.z >> 20u, packed.w >> 20u);
#endif
	return params;
}

float deferred_depth(ivec2 p_pixel) {
	return texelFetch(sampler2D(depth_gbuffer, SAMPLER_NEAREST_CLAMP), p_pixel, 0).r;
}

// View space position from the depth of the visibility pass (reverse Z, the projection of the vertex stage).
vec3 deferred_view_position(ivec2 p_pixel, float p_depth) {
	vec2 ndc = (vec2(p_pixel) + 0.5) * scene_data_block.data.screen_pixel_size * 2.0 - 1.0;
	vec4 position = scene_data_block.data.inv_projection_matrix * vec4(ndc, p_depth, 1.0);
	return position.xyz / position.w;
}

#ifdef NORMAL_MAP_USED
// Geometric (face) normal from the depth buffer, view space.
// Per screen axis, the side whose depth extrapolated from its two pixels is closest to the centre depth is taken
// (on a plane the device depth is linear in screen space), see https://atyuwen.github.io/posts/normal-reconstruction/.
// Where the second pixel is unusable (screen border, empty) the side's 1 pixel delta is compared instead
// (https://wickedengine.net/2019/09/22/improved-normal-reconstruction-from-depth/), p_fallback if no side is usable.
//TODO: consider precomputing with group shared memory
vec3 deferred_geometric_normal(ivec2 p_pixel, float p_depth, vec3 p_vertex, vec3 p_fallback) {
	ivec2 size = textureSize(sampler2D(depth_gbuffer, SAMPLER_NEAREST_CLAMP), 0);
	vec3 derivatives[2];
	for (int axis = 0; axis < 2; axis++) {
		ivec2 offset = axis == 0 ? ivec2(1, 0) : ivec2(0, 1);
		float best_error = 1e30;
		float best_depth = 0.0;
		int best_side = 0;
		for (int side = -1; side <= 1; side += 2) {
			ivec2 p1 = p_pixel + offset * side;
			ivec2 p2 = p1 + offset * side;
			if (any(lessThan(p1, ivec2(0))) || any(greaterThanEqual(p1, size))) {
				continue;
			}
			float d1 = deferred_depth(p1);
			if (d1 == 0.0) {
				continue; // Empty (far plane, reverse Z).
			}
			float error = abs(d1 - p_depth);
			if (all(greaterThanEqual(p2, ivec2(0))) && all(lessThan(p2, size))) {
				float d2 = deferred_depth(p2);
				if (d2 != 0.0) {
					error = abs(2.0 * d1 - d2 - p_depth);
				}
			}
			if (error < best_error) {
				best_error = error;
				best_depth = d1;
				best_side = side;
			}
		}
		if (best_side == 0) {
			return p_fallback;
		}
		derivatives[axis] = (deferred_view_position(p_pixel + offset * best_side, best_depth) - p_vertex) * float(best_side);
	}
	vec3 n = cross(derivatives[0], derivatives[1]);
	float n_length = length(n);
	if (!(n_length > 0.0)) {
		return p_fallback;
	}
	n /= n_length;
	return dot(n, p_vertex) > 0.0 ? -n : n;
}
#endif // NORMAL_MAP_USED

void main() {
	uint local = gl_GlobalInvocationID.x;
	if (local >= lighting_slot_counts.data[params.lighting_slot]) {
		return;
	}
	uint list_index = lighting_slot_offsets.data[params.lighting_slot] + local;

	uvec2 pixel = pixel_list.data[list_index];

	vec4 albedo_sample = imageLoad(albedo_gbuffer, ivec2(pixel));
	vec4 normal_sample = imageLoad(normal_gbuffer, ivec2(pixel));
	vec4 orm_sample = imageLoad(orm_gbuffer, ivec2(pixel));
	vec4 base_color = imageLoad(color_output, ivec2(pixel)); // Emission and alpha, written by the texturing pass.
	float depth = deferred_depth(ivec2(pixel));

	SceneData scene_data = scene_data_block.data;

	vec3 vertex = deferred_view_position(ivec2(pixel), depth);
	vec3 view = -normalize(vertex);
	vec3 normal = normalize(normal_sample.xyz * 2.0 - 1.0);
	// Same as the shading normal unless the material uses a normal map.
#ifdef NORMAL_MAP_USED
	vec3 geo_normal = deferred_geometric_normal(ivec2(pixel), depth, vertex, normal);
#else
	vec3 geo_normal = normal;
#endif
	vec3 albedo = albedo_sample.rgb;
	float alpha = base_color.a;
	float ao = orm_sample.r;
	float roughness = orm_sample.g;
	float metallic = orm_sample.b;
	float specular = orm_sample.a;
	float ao_light_affect = normal_sample.a;
	vec3 energy_compensation = vec3(1.0);

#if defined(LIGHT_RIM_USED) || defined(LIGHT_CLEARCOAT_USED) || defined(LIGHT_ANISOTROPY_USED) || defined(LIGHT_BACKLIGHT_USED) || defined(BENT_NORMAL_MAP_USED)
	DeferredExtendedParams extended = deferred_extended_params_load(ivec2(pixel));
#endif
#ifdef LIGHT_RIM_USED
	float rim = extended.rim;
	float rim_tint = extended.rim_tint;
#endif
#ifdef LIGHT_CLEARCOAT_USED
	float clearcoat = extended.clearcoat;
	float clearcoat_roughness = extended.clearcoat_roughness;
#endif
#ifdef LIGHT_ANISOTROPY_USED
	float anisotropy = extended.anisotropy;
	vec3 tangent = extended.tangent;
	vec3 binormal = extended.binormal;
#endif
#ifdef LIGHT_BACKLIGHT_USED
	vec3 backlight = extended.backlight;
#endif
#ifdef BENT_NORMAL_MAP_USED
	vec3 bent_normal_vector = extended.bent_normal;
#endif

	vec4 frag_coord = vec4(vec2(pixel) + 0.5, 0.0, 0.0); // Only .xy is used (shadow filter noise).
	vec2 screen_uv = frag_coord.xy * scene_data.screen_pixel_size;

	// Light cull masks need the pixel's instance -> taken from the visibility buffer.
	uvec2 payload = texelFetch(usampler2D(visibility_buffer, SAMPLER_NEAREST_CLAMP), ivec2(pixel), 0).xy;
	uint group = payload.y >> 16u;
	uint instance_index = (draw_records.data[group].flags & DRAW_FLAG_MULTIMESH) != 0u ? group : group + (payload.y & 0xFFFFu);

	uvec2 cluster_pos = pixel >> implementation_data.cluster_shift;
	uint cluster_offset = (implementation_data.cluster_width * cluster_pos.y + cluster_pos.x) * (implementation_data.max_cluster_element_count_div_32 + 32);

	uint cluster_z = uint(clamp((-vertex.z / scene_data.z_far) * 32.0, 0.0, 31.0));

	/////////////////////// LIGHTING //////////////////////////////
	//apply energy conservation

	vec3 direct_specular_light = vec3(0.0, 0.0, 0.0);
	vec3 indirect_specular_light = vec3(0.0, 0.0, 0.0);
	vec3 diffuse_light = vec3(0.0, 0.0, 0.0);
	vec3 ambient_light = vec3(0.0, 0.0, 0.0);

	/////////////////////// AMBIENT / ENVIRONMENT (sky radiance) //////////////////////////////

#ifndef AMBIENT_LIGHT_DISABLED
	// Use bent normal for indirect lighting where possible
#ifdef BENT_NORMAL_MAP_USED
	vec3 indirect_normal = bent_normal_vector;
#else
	vec3 indirect_normal = normal;
#endif

	if (bool(scene_data.flags & SCENE_DATA_FLAGS_USE_REFLECTION_CUBEMAP)) {
#ifdef LIGHT_ANISOTROPY_USED
		// https://google.github.io/filament/Filament.html#lighting/imagebasedlights/anisotropy
		vec3 anisotropic_direction = anisotropy >= 0.0 ? binormal : tangent;
		vec3 anisotropic_tangent = cross(anisotropic_direction, view);
		vec3 anisotropic_normal = cross(anisotropic_tangent, anisotropic_direction);
		vec3 bent_normal = normalize(mix(normal, anisotropic_normal, abs(anisotropy) * clamp(5.0 * roughness, 0.0, 1.0)));
		vec3 ref_vec = reflect(-view, bent_normal);
		ref_vec = mix(ref_vec, bent_normal, roughness * roughness);
#else
		vec3 ref_vec = reflect(-view, normal);
		ref_vec = mix(ref_vec, normal, roughness * roughness);
#endif

		float horizon = min(1.0 + dot(ref_vec, normal), 1.0);
		ref_vec = scene_data.radiance_inverse_xform * ref_vec;

#ifdef USE_RADIANCE_OCTMAP_ARRAY

		float roughness_lod, blend;

		blend = modf(sqrt(roughness) * MAX_ROUGHNESS_LOD, roughness_lod);

		// TODO: currently unsupported: requires derivatives of (potentially) user-provided data
		// float ref_lod = vec3_to_oct_lod(dFdx(ref_vec), dFdy(ref_vec), scene_data_block.data.radiance_pixel_size);
		float ref_lod = 0.0;
		vec2 ref_uv = vec3_to_oct_with_border(ref_vec, vec2(scene_data_block.data.radiance_border_size, 1.0 - scene_data_block.data.radiance_border_size * 2.0));
		vec3 indirect_sample_a = textureLod(sampler2DArray(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), vec3(ref_uv, roughness_lod), ref_lod).rgb;
		vec3 indirect_sample_b = textureLod(sampler2DArray(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), vec3(ref_uv, roughness_lod + 1), ref_lod).rgb;
		indirect_specular_light = mix(indirect_sample_a, indirect_sample_b, blend);

#else
		float roughness_lod = sqrt(roughness) * MAX_ROUGHNESS_LOD;
		vec2 ref_uv = vec3_to_oct_with_border(ref_vec, vec2(scene_data_block.data.radiance_border_size, 1.0 - scene_data_block.data.radiance_border_size * 2.0));
		indirect_specular_light = textureLod(sampler2D(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), ref_uv, roughness_lod).rgb;

#endif //USE_RADIANCE_OCTMAP_ARRAY
		indirect_specular_light *= scene_data.IBL_exposure_normalization;
		indirect_specular_light *= horizon * horizon;
		indirect_specular_light *= scene_data.ambient_light_color_energy.a;
	}

	if (bool(scene_data.flags & SCENE_DATA_FLAGS_USE_AMBIENT_LIGHT)) {
		ambient_light = scene_data.ambient_light_color_energy.rgb;

		if (bool(scene_data.flags & SCENE_DATA_FLAGS_USE_AMBIENT_CUBEMAP)) {
			vec3 ambient_dir = scene_data.radiance_inverse_xform * indirect_normal;
#ifdef USE_RADIANCE_OCTMAP_ARRAY
			// TODO: currently unsupported: requires derivatives of (potentially) user-provided data
			// float ambient_lod = vec3_to_oct_lod(dFdx(ambient_dir), dFdy(ambient_dir), scene_data_block.data.radiance_pixel_size);
			float ambient_lod = 0.0;
			vec2 ambient_uv = vec3_to_oct_with_border(ambient_dir, vec2(scene_data_block.data.radiance_border_size, 1.0 - scene_data_block.data.radiance_border_size * 2.0));
			vec3 cubemap_ambient = textureLod(sampler2DArray(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), vec3(ambient_uv, MAX_ROUGHNESS_LOD), ambient_lod).rgb;
#else
			float roughness_lod = MAX_ROUGHNESS_LOD;
			vec2 ambient_uv = vec3_to_oct_with_border(ambient_dir, vec2(scene_data_block.data.radiance_border_size, 1.0 - scene_data_block.data.radiance_border_size * 2.0));
			vec3 cubemap_ambient = textureLod(sampler2D(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), ambient_uv, roughness_lod).rgb;
#endif //USE_RADIANCE_OCTMAP_ARRAY
			cubemap_ambient *= scene_data.IBL_exposure_normalization;
			ambient_light = mix(ambient_light, cubemap_ambient * scene_data.ambient_light_color_energy.a, scene_data.ambient_color_sky_mix);
		}
	}

#ifdef LIGHT_CLEARCOAT_USED
	vec3 cc_specular_light = vec3(0.0);

	if (bool(scene_data.flags & SCENE_DATA_FLAGS_USE_REFLECTION_CUBEMAP)) {
		vec3 cc_ref_vec = reflect(-view, geo_normal);
		cc_ref_vec = mix(cc_ref_vec, geo_normal, mix(0.001, 0.1, clearcoat_roughness));

		vec3 cc_radiance_ref_vec = scene_data.radiance_inverse_xform * cc_ref_vec;
		float roughness_lod = sqrt(mix(0.001, 0.1, clearcoat_roughness)) * MAX_ROUGHNESS_LOD;
#ifdef USE_RADIANCE_OCTMAP_ARRAY

		float lod, blend;
		blend = modf(roughness_lod, lod);

		// TODO: currently unsupported: requires derivatives of (potentially) user-provided data
		// float ref_lod = vec3_to_oct_lod(dFdx(cc_radiance_ref_vec), dFdy(cc_radiance_ref_vec), scene_data_block.data.radiance_pixel_size);
		float ref_lod = 0.0;
		vec2 ref_uv = vec3_to_oct_with_border(cc_radiance_ref_vec, vec2(scene_data_block.data.radiance_border_size, 1.0 - scene_data_block.data.radiance_border_size * 2.0));
		vec3 clearcoat_sample_a = textureLod(sampler2DArray(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), vec3(ref_uv, lod), ref_lod).rgb;
		vec3 clearcoat_sample_b = textureLod(sampler2DArray(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), vec3(ref_uv, lod + 1), ref_lod).rgb;
		vec3 clearcoat_light = mix(clearcoat_sample_a, clearcoat_sample_b, blend);

#else
		vec2 ref_uv = vec3_to_oct_with_border(cc_radiance_ref_vec, vec2(scene_data_block.data.radiance_border_size, 1.0 - scene_data_block.data.radiance_border_size * 2.0));
		vec3 clearcoat_light = textureLod(sampler2D(radiance_octmap, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), ref_uv, roughness_lod).rgb;

#endif //USE_RADIANCE_OCTMAP_ARRAY
		cc_specular_light += clearcoat_light * scene_data.IBL_exposure_normalization * scene_data.ambient_light_color_energy.a;
	}
#endif // LIGHT_CLEARCOAT_USED

	// SSAO (computed by a compute pass after the depth pre-pass).
	if (bool(implementation_data.ss_effects_flags & SCREEN_SPACE_EFFECTS_FLAGS_USE_SSAO)) {
		float ssao = textureLod(sampler2D(ao_buffer, SAMPLER_LINEAR_CLAMP), screen_uv, 0.0).r;
		ao = min(ao, ssao);
		ao_light_affect = mix(ao_light_affect, max(ao_light_affect, implementation_data.ssao_light_affect), implementation_data.ssao_ao_affect);
	}

	//finalize ambient light here
	{
		ambient_light *= ao;
#ifndef SPECULAR_OCCLUSION_DISABLED
#ifdef BENT_NORMAL_MAP_USED
		// Apply cone to cone intersection with cosine weighted assumption:
		// https://blog.selfshadow.com/publications/s2016-shading-course/activision/s2016_pbs_activision_occlusion.pdf
		float cos_a_v = sqrt(1.0 - ao);
		float limited_roughness = max(roughness, 0.01); // Avoid artifacts at really low roughness.
		float cos_a_s = exp2((-log(10.0) / log(2.0)) * limited_roughness * limited_roughness);
		float cos_b = dot(bent_normal_vector, reflect(-view, normal));

		// Intersection between the spherical caps of the visibility and specular cone.
		// Based on Christopher Oat and Pedro V. Sander's "Ambient aperture lighting":
		// https://advances.realtimerendering.com/s2006/Chapter8-Ambient_Aperture_Lighting.pdf
		float r1 = acos(cos_a_v);
		float r2 = acos(cos_a_s);
		float d = acos(cos_b);
		float area = 0.0;

		if (d <= max(r1, r2) - min(r1, r2)) {
			// One cap is enclosed in the other.
			area = M_TAU - M_TAU * max(cos_a_v, cos_a_s);
		} else if (d >= r1 + r2) {
			// No intersection.
			area = 0.0;
		} else {
			float delta = abs(r1 - r2);
			float x = 1.0 - clamp((d - delta) / (r1 + r2 - delta), 0.0, 1.0);
			area = smoothstep(0.0, 1.0, x);
			area *= M_TAU - M_TAU * max(cos_a_v, cos_a_s);
		}

		float specular_occlusion = area / (M_TAU * (1.0 - cos_a_s));
		indirect_specular_light *= specular_occlusion;
#else // BENT_NORMAL_MAP_USED
		float specular_occlusion = (ambient_light.r * 0.3 + ambient_light.g * 0.59 + ambient_light.b * 0.11) * 2.0; // Luminance of ambient light.
		specular_occlusion = min(specular_occlusion * 4.0, 1.0); // This multiplication preserves speculars on bright areas.

		float reflective_f = (1.0 - roughness) * metallic;
		// 10.0 is a magic number, it gives the intended effect in most scenarios.
		// Low enough for occlusion, high enough for reaction to lights and shadows.
		specular_occlusion = max(min(reflective_f * specular_occlusion * 10.0, 1.0), specular_occlusion);
		indirect_specular_light *= specular_occlusion;
#endif // BENT_NORMAL_MAP_USED
#endif // SPECULAR_OCCLUSION_DISABLED
		ambient_light *= albedo.rgb;
	}
#endif // AMBIENT_LIGHT_DISABLED

	// convert ao to direct light ao
	ao = mix(1.0, ao, ao_light_affect);
//////////////////////////////////////////////////////////////////////////////////////////////

	//this saves some VGPRs
	vec3 f0 = F0(metallic, specular, albedo);

#ifdef LIGHT_CLEARCOAT_USED
	// The base layer's f0 is computed assuming an interface from air to an IOR
	// of 1.5, but the clear coat layer forms an interface from IOR 1.5 to IOR
	// 1.5. We recompute f0 by first computing its IOR, then reconverting to f0
	// by using the correct interface
	f0 = mix(f0, f0_Clear_Coat_To_Surface(f0), clearcoat);
#endif

#ifndef AMBIENT_LIGHT_DISABLED
	{
#if defined(DIFFUSE_TOON)
		//simplify for toon, as
		indirect_specular_light *= specular * metallic * albedo * 2.0;
#else
		// Base Layer
		float NdotV = clamp(dot(normal, view), 0.0001, 1.0);
		vec2 envBRDF = prefiltered_dfg(roughness, NdotV).xy;
		// Multiscattering
		energy_compensation = get_energy_compensation(f0, envBRDF.y);

		// cheap luminance approximation
		float f90 = clamp(50.0 * f0.g, metallic, 1.0);
		indirect_specular_light *= energy_compensation * ((f90 - f0) * envBRDF.x + f0 * envBRDF.y);

#ifdef LIGHT_CLEARCOAT_USED
		float geo_NdotV = max(dot(geo_normal, view), 0.0001); // We want to use geometric normal, not normal_map
		// The clearcoat layer assumes an IOR of 1.5 (4% reflectance).
		// Attenuate underlying diffuse/specular by clearcoat fresnel (ONLY fresnel, hence we don't just invert the BRDF below).
		float NdotV5 = SchlickFresnel(geo_NdotV);
		float F = mix(0.04, 1.0, NdotV5) * clearcoat;
		float cc_attenuation = 1.0 - F;

		ambient_light *= cc_attenuation;
		indirect_specular_light *= cc_attenuation;

		// Clearcoat Layer
		// We don't need DFG for clearcoat, so we can use the fresnel directly.
		indirect_specular_light += cc_specular_light * F;
#endif

#endif // DIFFUSE_TOON
	}

#endif // !AMBIENT_LIGHT_DISABLED

	/////////////////////// DIRECT LIGHTS (directional + clustered omni/spot) //////////////////////////////

	{ // Directional light.

		// Do shadow and lighting in two passes to reduce register pressure.
#ifndef SHADOWS_DISABLED
		uint shadow0 = 0;
		uint shadow1 = 0;

		for (uint i = 0; i < 8; i++) {
			if (i >= scene_data.directional_light_count) {
				break;
			}

			if (!bool(directional_lights.data[i].mask & instances.data[instance_index].layer_mask)) {
				continue; //not masked
			}

			float shadow = 1.0;

			if (directional_lights.data[i].shadow_opacity > 0.001) {
				float depth_z = -vertex.z;
				vec3 light_dir = directional_lights.data[i].direction;
				vec3 base_normal_bias = geo_normal * (1.0 - max(0.0, dot(light_dir, -geo_normal)));

#define BIAS_FUNC(m_var, m_idx)                                                                 \
	m_var.xyz += light_dir * directional_lights.data[i].shadow_bias[m_idx];                     \
	vec3 normal_bias = base_normal_bias * directional_lights.data[i].shadow_normal_bias[m_idx]; \
	normal_bias -= light_dir * dot(light_dir, normal_bias);                                     \
	m_var.xyz += normal_bias;

				{
					vec4 pssm_coord;
					float blur_factor;

					if (depth_z < directional_lights.data[i].shadow_split_offsets.x) {
						vec4 v = vec4(vertex, 1.0);

						BIAS_FUNC(v, 0)

						pssm_coord = (directional_lights.data[i].shadow_matrix1 * v);
						blur_factor = 1.0;
					} else if (depth_z < directional_lights.data[i].shadow_split_offsets.y) {
						vec4 v = vec4(vertex, 1.0);

						BIAS_FUNC(v, 1)

						pssm_coord = (directional_lights.data[i].shadow_matrix2 * v);
						// Adjust shadow blur with reference to the first split to reduce discrepancy between shadow splits.
						blur_factor = directional_lights.data[i].shadow_split_offsets.x / directional_lights.data[i].shadow_split_offsets.y;
					} else if (depth_z < directional_lights.data[i].shadow_split_offsets.z) {
						vec4 v = vec4(vertex, 1.0);

						BIAS_FUNC(v, 2)

						pssm_coord = (directional_lights.data[i].shadow_matrix3 * v);
						// Adjust shadow blur with reference to the first split to reduce discrepancy between shadow splits.
						blur_factor = directional_lights.data[i].shadow_split_offsets.x / directional_lights.data[i].shadow_split_offsets.z;
					} else {
						vec4 v = vec4(vertex, 1.0);

						BIAS_FUNC(v, 3)

						pssm_coord = (directional_lights.data[i].shadow_matrix4 * v);
						// Adjust shadow blur with reference to the first split to reduce discrepancy between shadow splits.
						blur_factor = directional_lights.data[i].shadow_split_offsets.x / directional_lights.data[i].shadow_split_offsets.w;
					}

					pssm_coord /= pssm_coord.w;

					shadow = sample_directional_pcf_shadow(directional_shadow_atlas, scene_data.directional_shadow_pixel_size * directional_lights.data[i].soft_shadow_scale * (blur_factor + (1.0 - blur_factor) * float(directional_lights.data[i].blend_splits)), pssm_coord, scene_data.taa_frame_count, frag_coord);

					if (directional_lights.data[i].blend_splits) {
						float pssm_blend;
						float blur_factor2;

						if (depth_z < directional_lights.data[i].shadow_split_offsets.x) {
							vec4 v = vec4(vertex, 1.0);
							BIAS_FUNC(v, 1)
							pssm_coord = (directional_lights.data[i].shadow_matrix2 * v);
							pssm_blend = smoothstep(directional_lights.data[i].shadow_split_offsets.x - directional_lights.data[i].shadow_split_offsets.x * 0.1, directional_lights.data[i].shadow_split_offsets.x, depth_z);
							// Adjust shadow blur with reference to the first split to reduce discrepancy between shadow splits.
							blur_factor2 = directional_lights.data[i].shadow_split_offsets.x / directional_lights.data[i].shadow_split_offsets.y;
						} else if (depth_z < directional_lights.data[i].shadow_split_offsets.y) {
							vec4 v = vec4(vertex, 1.0);
							BIAS_FUNC(v, 2)
							pssm_coord = (directional_lights.data[i].shadow_matrix3 * v);
							pssm_blend = smoothstep(directional_lights.data[i].shadow_split_offsets.y - directional_lights.data[i].shadow_split_offsets.y * 0.1, directional_lights.data[i].shadow_split_offsets.y, depth_z);
							// Adjust shadow blur with reference to the first split to reduce discrepancy between shadow splits.
							blur_factor2 = directional_lights.data[i].shadow_split_offsets.x / directional_lights.data[i].shadow_split_offsets.z;
						} else if (depth_z < directional_lights.data[i].shadow_split_offsets.z) {
							vec4 v = vec4(vertex, 1.0);
							BIAS_FUNC(v, 3)
							pssm_coord = (directional_lights.data[i].shadow_matrix4 * v);
							pssm_blend = smoothstep(directional_lights.data[i].shadow_split_offsets.z - directional_lights.data[i].shadow_split_offsets.z * 0.1, directional_lights.data[i].shadow_split_offsets.z, depth_z);
							// Adjust shadow blur with reference to the first split to reduce discrepancy between shadow splits.
							blur_factor2 = directional_lights.data[i].shadow_split_offsets.x / directional_lights.data[i].shadow_split_offsets.w;
						} else {
							pssm_blend = 0.0; //if no blend, same coord will be used (divide by z will result in same value, and already cached)
							blur_factor2 = 1.0;
						}

						pssm_coord /= pssm_coord.w;

						float shadow2 = sample_directional_pcf_shadow(directional_shadow_atlas, scene_data.directional_shadow_pixel_size * directional_lights.data[i].soft_shadow_scale * (blur_factor2 + (1.0 - blur_factor2) * float(directional_lights.data[i].blend_splits)), pssm_coord, scene_data.taa_frame_count, frag_coord);
						shadow = mix(shadow, shadow2, pssm_blend);
					}
				}

				shadow = mix(shadow, 1.0, smoothstep(directional_lights.data[i].fade_from, directional_lights.data[i].fade_to, vertex.z)); //done with negative values for performance

#undef BIAS_FUNC
			} // shadows

			if (i < 4) {
				shadow0 |= uint(clamp(shadow * 255.0, 0.0, 255.0)) << (i * 8);
			} else {
				shadow1 |= uint(clamp(shadow * 255.0, 0.0, 255.0)) << ((i - 4) * 8);
			}
		}
#endif // SHADOWS_DISABLED

		for (uint i = 0; i < 8; i++) {
			if (i >= scene_data.directional_light_count) {
				break;
			}

			if (!bool(directional_lights.data[i].mask & instances.data[instance_index].layer_mask)) {
				continue; //not masked
			}

			float shadow = 1.0;
#ifndef SHADOWS_DISABLED
			if (i < 4) {
				shadow = float(shadow0 >> (i * 8u) & 0xFFu) / 255.0;
			} else {
				shadow = float(shadow1 >> ((i - 4u) * 8u) & 0xFFu) / 255.0;
			}

			shadow = mix(1.0, shadow, directional_lights.data[i].shadow_opacity);
#endif

			light_compute(normal, directional_lights.data[i].direction, normalize(view),
					directional_lights.data[i].color * directional_lights.data[i].energy,
					true, shadow, f0, roughness, metallic, directional_lights.data[i].specular, albedo, alpha, energy_compensation,
#ifdef LIGHT_BACKLIGHT_USED
					backlight,
#endif
#ifdef LIGHT_RIM_USED
					rim, rim_tint,
#endif
#ifdef LIGHT_CLEARCOAT_USED
					clearcoat, clearcoat_roughness, geo_normal,
#endif // LIGHT_CLEARCOAT_USED
#ifdef LIGHT_ANISOTROPY_USED
					binormal,
					tangent, anisotropy,
#endif
					diffuse_light,
					direct_specular_light);
		}
	}

	{ //omni lights

		uint cluster_omni_offset = cluster_offset;

		uint item_min;
		uint item_max;
		uint item_from;
		uint item_to;

		cluster_get_item_range(cluster_omni_offset + implementation_data.max_cluster_element_count_div_32 + cluster_z, item_min, item_max, item_from, item_to);

		item_from = subgroupBroadcastFirst(subgroupMin(item_from));
		item_to = subgroupBroadcastFirst(subgroupMax(item_to));

		for (uint i = item_from; i < item_to; i++) {
			uint mask = cluster_buffer.data[cluster_omni_offset + i];
			mask &= cluster_get_range_clip_mask(i, item_min, item_max);

			uint merged_mask = subgroupBroadcastFirst(subgroupOr(mask));
			while (merged_mask != 0) {
				uint bit = findMSB(merged_mask);
				merged_mask &= ~(1u << bit);

				if (((1u << bit) & mask) == 0) { //do not process if not originally here
					continue;
				}

				uint light_index = 32 * i + bit;

				if (!bool(omni_lights.data[light_index].mask & instances.data[instance_index].layer_mask)) {
					continue; //not masked
				}

				light_process_omni(light_index, vertex, view, normal, f0, roughness, metallic, scene_data.taa_frame_count, albedo, alpha, energy_compensation, frag_coord,
#ifdef LIGHT_BACKLIGHT_USED
						backlight,
#endif
#ifdef LIGHT_RIM_USED
						rim,
						rim_tint,
#endif
#ifdef LIGHT_CLEARCOAT_USED
						clearcoat, clearcoat_roughness, geo_normal,
#endif // LIGHT_CLEARCOAT_USED
#ifdef LIGHT_ANISOTROPY_USED
						binormal, tangent, anisotropy,
#endif
						diffuse_light, direct_specular_light);
			}
		}
	}

	{ //spot lights

		uint cluster_spot_offset = cluster_offset + implementation_data.cluster_type_size;

		uint item_min;
		uint item_max;
		uint item_from;
		uint item_to;

		cluster_get_item_range(cluster_spot_offset + implementation_data.max_cluster_element_count_div_32 + cluster_z, item_min, item_max, item_from, item_to);

		item_from = subgroupBroadcastFirst(subgroupMin(item_from));
		item_to = subgroupBroadcastFirst(subgroupMax(item_to));

		for (uint i = item_from; i < item_to; i++) {
			uint mask = cluster_buffer.data[cluster_spot_offset + i];
			mask &= cluster_get_range_clip_mask(i, item_min, item_max);

			uint merged_mask = subgroupBroadcastFirst(subgroupOr(mask));
			while (merged_mask != 0) {
				uint bit = findMSB(merged_mask);
				merged_mask &= ~(1u << bit);

				if (((1u << bit) & mask) == 0) { //do not process if not originally here
					continue;
				}

				uint light_index = 32 * i + bit;

				if (!bool(spot_lights.data[light_index].mask & instances.data[instance_index].layer_mask)) {
					continue; //not masked
				}

				light_process_spot(light_index, vertex, view, normal, f0, roughness, metallic, scene_data.taa_frame_count, albedo, alpha, energy_compensation, frag_coord,
#ifdef LIGHT_BACKLIGHT_USED
						backlight,
#endif
#ifdef LIGHT_RIM_USED
						rim,
						rim_tint,
#endif
#ifdef LIGHT_CLEARCOAT_USED
						clearcoat, clearcoat_roughness, geo_normal,
#endif // LIGHT_CLEARCOAT_USED
#ifdef LIGHT_ANISOTROPY_USED
						binormal, tangent, anisotropy,
#endif
						diffuse_light, direct_specular_light);
			}
		}
	}

	/////////////////////// OUTPUT /////////////////////////////

	//nothing happens, so a tree-ssa optimizer will result in no fragment shader :)

	// multiply by albedo
	diffuse_light *= albedo; // ambient must be multiplied by albedo at the end

	// apply direct light AO
	diffuse_light *= ao;
	direct_specular_light *= ao;

	// apply metallic
	diffuse_light *= 1.0 - metallic;
	ambient_light *= 1.0 - metallic;

	// Emission (and alpha) come from the texturing pass.
	imageStore(color_output, ivec2(pixel), vec4(base_color.rgb + ambient_light + diffuse_light + direct_specular_light + indirect_specular_light, alpha));
}

#endif // DEFERRED_PASS_LIGHTING
