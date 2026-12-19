/**************************************************************************/
/*  scene_shader_vs_deferred_clustered.cpp                                    */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "scene_shader_vs_deferred_clustered.h"

#include "core/config/project_settings.h"
#include "core/math/math_defs.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/vs_deferred_clustered/render_vs_deferred_clustered.h"
#include "servers/rendering/shader_compiler.h"

using namespace RendererSceneRenderImplementation;

void SceneShaderVsDeferredClustered::ShaderData::set_code(const String &p_code) {
	//compile

	code = p_code;
	ubo_size = 0;
	uniforms.clear();
	for (uint32_t i = 0; i < PIPELINE_VERSION_MAX; i++) {
		vertex_input_masks[i].store(0);
	}

	if (code.is_empty()) {
		return; //just invalid, but no error
	}

	ShaderCompiler::GeneratedCode gen_code;

	blend_mode = BLEND_MODE_MIX;
	depth_test_disabledi = 0;
	depth_test_invertedi = 0;
	alpha_antialiasing_mode = ALPHA_ANTIALIASING_OFF;
	int cull_modei = RSE::CULL_MODE_BACK;

	uses_point_size = false;
	uses_alpha = false;
	uses_alpha_clip = false;
	uses_alpha_antialiasing = false;
	uses_blend_alpha = false;
	uses_depth_prepass_alpha = false;
	uses_discard = false;

	uses_vertex = false;
	uses_position = false;
	writes_modelview_or_projection = false;
	uses_z_clip_scale = false;

	int depth_drawi = DEPTH_DRAW_OPAQUE;

	ShaderCompiler::IdentifierActions actions;
	actions.entry_point_stages["vertex"] = ShaderCompiler::STAGE_VERTEX;
	actions.entry_point_stages["fragment"] = ShaderCompiler::STAGE_FRAGMENT;

	actions.render_mode_values["blend_add"] = Pair<int *, int>(&blend_mode, BLEND_MODE_ADD);
	actions.render_mode_values["blend_mix"] = Pair<int *, int>(&blend_mode, BLEND_MODE_MIX);
	actions.render_mode_values["blend_sub"] = Pair<int *, int>(&blend_mode, BLEND_MODE_SUB);
	actions.render_mode_values["blend_mul"] = Pair<int *, int>(&blend_mode, BLEND_MODE_MUL);
	actions.render_mode_values["blend_premul_alpha"] = Pair<int *, int>(&blend_mode, BLEND_MODE_PREMULTIPLIED_ALPHA);

	actions.render_mode_values["alpha_to_coverage"] = Pair<int *, int>(&alpha_antialiasing_mode, ALPHA_ANTIALIASING_ALPHA_TO_COVERAGE);
	actions.render_mode_values["alpha_to_coverage_and_one"] = Pair<int *, int>(&alpha_antialiasing_mode, ALPHA_ANTIALIASING_ALPHA_TO_COVERAGE_AND_TO_ONE);

	actions.render_mode_values["depth_draw_never"] = Pair<int *, int>(&depth_drawi, DEPTH_DRAW_DISABLED);
	actions.render_mode_values["depth_draw_opaque"] = Pair<int *, int>(&depth_drawi, DEPTH_DRAW_OPAQUE);
	actions.render_mode_values["depth_draw_always"] = Pair<int *, int>(&depth_drawi, DEPTH_DRAW_ALWAYS);

	actions.render_mode_values["depth_test_disabled"] = Pair<int *, int>(&depth_test_disabledi, 1);
	actions.render_mode_values["depth_test_inverted"] = Pair<int *, int>(&depth_test_invertedi, 1);

	actions.render_mode_values["cull_disabled"] = Pair<int *, int>(&cull_modei, RSE::CULL_MODE_DISABLED);
	actions.render_mode_values["cull_front"] = Pair<int *, int>(&cull_modei, RSE::CULL_MODE_FRONT);
	actions.render_mode_values["cull_back"] = Pair<int *, int>(&cull_modei, RSE::CULL_MODE_BACK);

	actions.usage_flag_pointers["ALPHA"] = &uses_alpha;
	actions.usage_flag_pointers["ALPHA_SCISSOR_THRESHOLD"] = &uses_alpha_clip;
	actions.usage_flag_pointers["ALPHA_HASH_SCALE"] = &uses_alpha_clip;
	actions.usage_flag_pointers["ALPHA_ANTIALIASING_EDGE"] = &uses_alpha_antialiasing;
	actions.usage_flag_pointers["ALPHA_TEXTURE_COORDINATE"] = &uses_alpha_antialiasing;
	actions.render_mode_flags["depth_prepass_alpha"] = &uses_depth_prepass_alpha;

	actions.usage_flag_pointers["DISCARD"] = &uses_discard;

	actions.usage_flag_pointers["POINT_SIZE"] = &uses_point_size;
	actions.usage_flag_pointers["POINT_COORD"] = &uses_point_size;

	actions.write_flag_pointers["MODELVIEW_MATRIX"] = &writes_modelview_or_projection;
	actions.write_flag_pointers["PROJECTION_MATRIX"] = &writes_modelview_or_projection;
	actions.write_flag_pointers["VERTEX"] = &uses_vertex;
	actions.write_flag_pointers["POSITION"] = &uses_position;
	actions.write_flag_pointers["Z_CLIP_SCALE"] = &uses_z_clip_scale;

	actions.uniforms = &uniforms;

	Error err = OK;
	{
		MutexLock lock(SceneShaderVsDeferredClustered::singleton_mutex);
		err = SceneShaderVsDeferredClustered::singleton->compiler.compile(RSE::SHADER_SPATIAL, code, &actions, path, gen_code);
	}

	if (err != OK) {
		pipeline_hash_map.clear_pipelines();
		deferred_texturing_pipeline.free();
		deferred_lighting_pipeline.free();

		if (forward_version.is_valid()) {
			SceneShaderVsDeferredClustered::singleton->shader.version_free(forward_version);
			forward_version = RID();
		}
		if (texturing_version.is_valid()) {
			SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_texturing_shader()->version_free(texturing_version);
			texturing_version = RID();
		}
		if (lighting_version.is_valid()) {
			SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_lighting_shader()->version_free(lighting_version);
			lighting_version = RID();
		}
		ERR_FAIL_MSG("Shader compilation failed.");
	}

	if (forward_version.is_null()) {
		forward_version = SceneShaderVsDeferredClustered::singleton->shader.version_create(false);
	}

	depth_draw = DepthDraw(depth_drawi);
	if (depth_test_disabledi) {
		depth_test = DEPTH_TEST_DISABLED;
	} else if (depth_test_invertedi) {
		depth_test = DEPTH_TEST_ENABLED_INVERTED;
	} else {
		depth_test = DEPTH_TEST_ENABLED;
	}
	cull_mode = RSE::CullMode(cull_modei);
	uses_screen_texture = gen_code.uses_screen_texture;
	uses_depth_texture = gen_code.uses_depth_texture;

	SceneShaderVsDeferredClustered::singleton->shader.version_set_code(forward_version, gen_code.code, gen_code.uniforms, gen_code.stage_globals[ShaderCompiler::STAGE_VERTEX], gen_code.stage_globals[ShaderCompiler::STAGE_FRAGMENT], gen_code.defines);

	ubo_size = gen_code.uniform_total_size;
	ubo_offsets = gen_code.uniform_offsets;
	texture_uniforms = gen_code.texture_uniforms;

	pipeline_hash_map.clear_pipelines();

	// If any form of Alpha Antialiasing is enabled, set the blend mode to alpha to coverage.
	if (alpha_antialiasing_mode != ALPHA_ANTIALIASING_OFF) {
		blend_mode = BLEND_MODE_ALPHA_TO_COVERAGE;
	}

	uses_blend_alpha = blend_mode_uses_blend_alpha(BlendMode(blend_mode));

	if (SceneShaderVsDeferredClustered::singleton->deferred_shading_available) {
		ShaderCompiler::GeneratedCode deferred_gen_code;
		{
			MutexLock lock(SceneShaderVsDeferredClustered::singleton_mutex);
			err = SceneShaderVsDeferredClustered::singleton->compiler.compile(RSE::SHADER_DEFERRED, code, &actions, path, deferred_gen_code);
		}
		ERR_FAIL_COND_MSG(err != OK, "Deferred shader compilation failed.");

		{
			if (texturing_version.is_null()) {
				texturing_version = SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_texturing_shader()->version_create(false);
			}
			deferred_texturing_pipeline.free();
			SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_texturing_shader()->version_set_compute_code(texturing_version, deferred_gen_code.code, deferred_gen_code.uniforms, deferred_gen_code.stage_globals[ShaderCompiler::STAGE_COMPUTE], deferred_gen_code.defines);
			const RID deferred_shader_rid = SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_texturing_shader()->version_get_shader(texturing_version, 0);
			ERR_FAIL_COND_MSG(deferred_shader_rid.is_null(), "Deferred texturing shader compilation failed.");
			deferred_texturing_pipeline.create_compute_pipeline(deferred_shader_rid);
		}
		{
			if (lighting_version.is_null()) {
				lighting_version = SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_lighting_shader()->version_create(false);
			}
			deferred_lighting_pipeline.free();
			SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_lighting_shader()->version_set_compute_code(lighting_version, deferred_gen_code.code, deferred_gen_code.uniforms, deferred_gen_code.stage_globals[ShaderCompiler::STAGE_COMPUTE], deferred_gen_code.defines);
			const RID deferred_shader_rid = SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_lighting_shader()->version_get_shader(lighting_version, 0);
			ERR_FAIL_COND_MSG(deferred_shader_rid.is_null(), "Deferred lighting shader compilation failed.");
			deferred_lighting_pipeline.create_compute_pipeline(deferred_shader_rid);
		}
	}
}

bool SceneShaderVsDeferredClustered::ShaderData::is_animated() const {
	return false; // Dummy: required by MaterialStorage::ShaderData, BaseMaterial3D never uses TIME.
}

bool SceneShaderVsDeferredClustered::ShaderData::casts_shadows() const {
	bool has_read_screen_alpha = uses_screen_texture || uses_depth_texture;
	bool has_base_alpha = (uses_alpha && (!uses_alpha_clip || uses_alpha_antialiasing)) || has_read_screen_alpha;
	bool has_alpha = has_base_alpha || uses_blend_alpha;

	return !has_alpha || (uses_depth_prepass_alpha && !(depth_draw == DEPTH_DRAW_DISABLED || depth_test != DEPTH_TEST_ENABLED));
}

RenderingServerTypes::ShaderNativeSourceCode SceneShaderVsDeferredClustered::ShaderData::get_native_source_code() const {
	if (forward_version.is_valid()) {
		return SceneShaderVsDeferredClustered::singleton->shader.version_get_native_source_code(forward_version);
	} else {
		return RenderingServerTypes::ShaderNativeSourceCode();
	}
}

Pair<ShaderRD *, RID> SceneShaderVsDeferredClustered::ShaderData::get_native_shader_and_version() const {
	if (forward_version.is_valid()) {
		return { &SceneShaderVsDeferredClustered::singleton->shader, forward_version };
	} else {
		return {};
	}
}

void SceneShaderVsDeferredClustered::ShaderData::_create_pipeline(PipelineKey p_pipeline_key) {
	// Color pass -> attachment 0: Color.
	RD::PipelineColorBlendState blend_state;
	RD::PipelineDepthStencilState depth_stencil_state;
	RD::PipelineMultisampleState multisample_state;

	if (depth_test != DEPTH_TEST_DISABLED) {
		depth_stencil_state.enable_depth_test = true;
		depth_stencil_state.enable_depth_write = depth_draw != DEPTH_DRAW_DISABLED ? true : false;
		depth_stencil_state.depth_compare_operator = RD::COMPARE_OP_GREATER_OR_EQUAL;

		if (depth_test == DEPTH_TEST_ENABLED_INVERTED) {
			depth_stencil_state.depth_compare_operator = RD::COMPARE_OP_LESS;
		}
	}

	if (p_pipeline_key.version == PIPELINE_VERSION_COLOR_PASS) {
		if (p_pipeline_key.color_pass_flags & PIPELINE_COLOR_PASS_FLAG_TRANSPARENT) {
			if (alpha_antialiasing_mode == ALPHA_ANTIALIASING_ALPHA_TO_COVERAGE) {
				multisample_state.enable_alpha_to_coverage = true;
			} else if (alpha_antialiasing_mode == ALPHA_ANTIALIASING_ALPHA_TO_COVERAGE_AND_TO_ONE) {
				multisample_state.enable_alpha_to_coverage = true;
				multisample_state.enable_alpha_to_one = true;
			}

			blend_state.attachments = { blend_mode_to_blend_attachment(BlendMode(blend_mode)) };

			if (depth_draw == DEPTH_DRAW_OPAQUE) {
				depth_stencil_state.enable_depth_write = false; //alpha does not draw depth
			}
		} else {
			blend_state = RD::PipelineColorBlendState::create_disabled(1);

			// The depth pre-pass always runs, so there is no need to write depth again.
			// In addition we can use COMPARE_OP_EQUAL instead of COMPARE_OP_LESS_OR_EQUAL.
			depth_stencil_state.depth_compare_operator = RD::COMPARE_OP_EQUAL;
			depth_stencil_state.enable_depth_write = false;
		}
	} else if (p_pipeline_key.version == PIPELINE_VERSION_DEPTH_PASS_WITH_NORMAL_AND_ROUGHNESS || p_pipeline_key.version == PIPELINE_VERSION_VISIBILITY_PASS) {
		blend_state = RD::PipelineColorBlendState::create_disabled(1);
	}

	static const RD::RenderPrimitive primitive_rd_table[RSE::PRIMITIVE_MAX] = {
		RD::RENDER_PRIMITIVE_POINTS,
		RD::RENDER_PRIMITIVE_LINES,
		RD::RENDER_PRIMITIVE_LINESTRIPS,
		RD::RENDER_PRIMITIVE_TRIANGLES,
		RD::RENDER_PRIMITIVE_TRIANGLE_STRIPS,
	};
	RD::RenderPrimitive primitive_rd = uses_point_size ? RD::RENDER_PRIMITIVE_POINTS : primitive_rd_table[p_pipeline_key.primitive_type];

	RD::PipelineRasterizationState raster_state;
	raster_state.cull_mode = p_pipeline_key.cull_mode;

	// Convert the specialization from the key to a pipeline specialization constant.
	Vector<RD::PipelineSpecializationConstant> specialization_constants;
	RD::PipelineSpecializationConstant sc;
	sc.type = RD::PIPELINE_SPECIALIZATION_CONSTANT_TYPE_INT;
	sc.constant_id = 0;
	sc.int_value = p_pipeline_key.shader_specialization.packed_0;
	specialization_constants.push_back(sc);

	RID shader_rid = get_shader_variant(p_pipeline_key.version);
	ERR_FAIL_COND(shader_rid.is_null());

	RID pipeline = RD::get_singleton()->render_pipeline_create(shader_rid, p_pipeline_key.framebuffer_format_id, p_pipeline_key.vertex_format_id, primitive_rd, raster_state, multisample_state, depth_stencil_state, blend_state, 0, 0, specialization_constants);
	ERR_FAIL_COND(pipeline.is_null());

	pipeline_hash_map.add_compiled_pipeline(p_pipeline_key.hash(), pipeline);
}

RD::PolygonCullMode SceneShaderVsDeferredClustered::ShaderData::get_cull_mode_from_cull_variant(CullVariant p_cull_variant) {
	const RD::PolygonCullMode cull_mode_rd_table[CULL_VARIANT_MAX][3] = {
		{ RD::POLYGON_CULL_DISABLED, RD::POLYGON_CULL_FRONT, RD::POLYGON_CULL_BACK },
		{ RD::POLYGON_CULL_DISABLED, RD::POLYGON_CULL_BACK, RD::POLYGON_CULL_FRONT },
		{ RD::POLYGON_CULL_DISABLED, RD::POLYGON_CULL_DISABLED, RD::POLYGON_CULL_DISABLED }
	};

	return cull_mode_rd_table[p_cull_variant][cull_mode];
}

RID SceneShaderVsDeferredClustered::ShaderData::get_shader_variant(PipelineVersion p_pipeline_version) const {
	if (forward_version.is_valid()) {
		ERR_FAIL_NULL_V(SceneShaderVsDeferredClustered::singleton, RID());
		return SceneShaderVsDeferredClustered::singleton->shader.version_get_shader(forward_version, p_pipeline_version);
	} else {
		return RID();
	}
}

uint64_t SceneShaderVsDeferredClustered::ShaderData::get_vertex_input_mask(PipelineVersion p_pipeline_version) {
	// Vertex input masks require knowledge of the shader. Since querying the shader can be expensive due to high contention and the necessary mutex, we cache the result instead.
	uint64_t input_mask = vertex_input_masks[p_pipeline_version].load(std::memory_order_relaxed);
	if (input_mask == 0) {
		RID shader_rid = get_shader_variant(p_pipeline_version);
		ERR_FAIL_COND_V(shader_rid.is_null(), 0);

		input_mask = RD::get_singleton()->shader_get_vertex_input_attribute_mask(shader_rid);
		vertex_input_masks[p_pipeline_version].store(input_mask, std::memory_order_relaxed);
	}

	return input_mask;
}

bool SceneShaderVsDeferredClustered::ShaderData::is_valid() const {
	if (forward_version.is_valid()) {
		ERR_FAIL_NULL_V(SceneShaderVsDeferredClustered::singleton, false);
		return SceneShaderVsDeferredClustered::singleton->shader.version_is_valid(forward_version);
	} else {
		return false;
	}
}

SceneShaderVsDeferredClustered::ShaderData::ShaderData() {
	pipeline_hash_map.set_creation_object_and_function(this, &ShaderData::_create_pipeline);
	pipeline_hash_map.set_compilations(SceneShaderVsDeferredClustered::singleton->pipeline_compilations, &SceneShaderVsDeferredClustered::singleton_mutex);
}

SceneShaderVsDeferredClustered::ShaderData::~ShaderData() {
	pipeline_hash_map.clear_pipelines();

	if (forward_version.is_valid()) {
		ERR_FAIL_NULL(SceneShaderVsDeferredClustered::singleton);
		SceneShaderVsDeferredClustered::singleton->shader.version_free(forward_version);
	}

	{
		if (deferred_texturing_pipeline.get_rid().is_valid()) {
			deferred_texturing_pipeline.free();
		}

		if (texturing_version.is_valid()) {
			ERR_FAIL_NULL(SceneShaderVsDeferredClustered::singleton);
			SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_texturing_shader()->version_free(texturing_version);
		}
	}

	{
		if (deferred_lighting_pipeline.get_rid().is_valid()) {
			deferred_lighting_pipeline.free();
		}

		if (lighting_version.is_valid()) {
			ERR_FAIL_NULL(SceneShaderVsDeferredClustered::singleton);
			SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_lighting_shader()->version_free(lighting_version);
		}
	}
}

RendererRD::MaterialStorage::ShaderData *SceneShaderVsDeferredClustered::_create_shader_func() {
	MutexLock lock(SceneShaderVsDeferredClustered::singleton_mutex);
	return memnew(ShaderData);
}

void SceneShaderVsDeferredClustered::MaterialData::set_render_priority(int p_priority) {
	priority = p_priority - RSE::MATERIAL_RENDER_PRIORITY_MIN; //8 bits
}

bool SceneShaderVsDeferredClustered::MaterialData::update_parameters(const HashMap<StringName, Variant> &p_parameters, bool p_uniform_dirty, bool p_textures_dirty) {
	if (shader_data->forward_version.is_valid()) {
		RID forward_shader_rid = SceneShaderVsDeferredClustered::singleton->shader.version_get_shader(shader_data->forward_version, 0);

		RID deferred_shader_rid;
		if (SceneShaderVsDeferredClustered::singleton->deferred_shading_available) {
			deferred_shader_rid = SceneShaderVsDeferredClustered::singleton->deferred_scene_shader.get_texturing_shader()->version_get_shader(shader_data->texturing_version, 0);
		}

		MutexLock lock(SceneShaderVsDeferredClustered::singleton_mutex);
		const bool forward_set_update = update_parameters_uniform_set(p_parameters, p_uniform_dirty, p_textures_dirty, shader_data->uniforms, shader_data->ubo_offsets.ptr(), shader_data->texture_uniforms, shader_data->default_texture_params, shader_data->ubo_size, uniform_set, forward_shader_rid, RenderVsDeferredClustered::MATERIAL_UNIFORM_SET, true, true);

		// Deferred shading is unavailable, or this material's compute shader failed to compile.
		if (deferred_shader_rid.is_null()) {
			return forward_set_update;
		}
		const bool deferred_set_update = update_parameters_uniform_set(p_parameters, p_uniform_dirty, p_textures_dirty, shader_data->uniforms, shader_data->ubo_offsets.ptr(), shader_data->texture_uniforms, shader_data->default_texture_params, shader_data->ubo_size, deferred_uniform_set, deferred_shader_rid, RenderVsDeferredClustered::MATERIAL_UNIFORM_SET, true, true);

		return forward_set_update || deferred_set_update;
	} else {
		return false;
	}
}

SceneShaderVsDeferredClustered::MaterialData::~MaterialData() {
	free_parameters_uniform_set(uniform_set);
	free_parameters_uniform_set(deferred_uniform_set);
}

RendererRD::MaterialStorage::MaterialData *SceneShaderVsDeferredClustered::_create_material_func(ShaderData *p_shader) {
	MaterialData *material_data = memnew(MaterialData);
	material_data->shader_data = p_shader;
	//update will happen later anyway so do nothing.
	return material_data;
}

SceneShaderVsDeferredClustered *SceneShaderVsDeferredClustered::singleton = nullptr;
Mutex SceneShaderVsDeferredClustered::singleton_mutex;

SceneShaderVsDeferredClustered::SceneShaderVsDeferredClustered() {
	// there should be only one of these, contained within our RenderVsDeferredClustered singleton.
	singleton = this;
}

SceneShaderVsDeferredClustered::~SceneShaderVsDeferredClustered() {
	RendererRD::MaterialStorage *material_storage = RendererRD::MaterialStorage::get_singleton();

	RD::get_singleton()->free_rid(default_vec4_xform_buffer);
	RD::get_singleton()->free_rid(shadow_sampler);

	material_storage->shader_free(default_shader);
	material_storage->material_free(default_material);
}

void SceneShaderVsDeferredClustered::init(const String p_defines) {
	RendererRD::MaterialStorage *material_storage = RendererRD::MaterialStorage::get_singleton();

	{
		// Must match PipelineVersion.
		Vector<String> shader_versions;
		shader_versions.push_back("\n#define MODE_RENDER_DEPTH\n"); // PIPELINE_VERSION_DEPTH_PASS
		shader_versions.push_back("\n#define MODE_RENDER_DEPTH\n#define MODE_DUAL_PARABOLOID\n"); // PIPELINE_VERSION_DEPTH_PASS_DP
		shader_versions.push_back("\n#define MODE_RENDER_DEPTH\n#define MODE_RENDER_NORMAL_ROUGHNESS\n"); // PIPELINE_VERSION_DEPTH_PASS_WITH_NORMAL_AND_ROUGHNESS
		shader_versions.push_back(""); // PIPELINE_VERSION_COLOR_PASS (opaque and transparent)
		shader_versions.push_back("\n#define MODE_RENDER_DEPTH\n#define MODE_RENDER_VISIBILITY\n"); // PIPELINE_VERSION_VISIBILITY_PASS

		Vector<uint64_t> dynamic_buffers;
		dynamic_buffers.push_back(ShaderRD::DynamicBuffer::encode(RenderVsDeferredClustered::RENDER_PASS_UNIFORM_SET, 2));
		shader.initialize(shader_versions, p_defines, Vector<RD::PipelineImmutableSampler>(), dynamic_buffers);
	}

	if (RD::get_singleton()->has_feature(RD::SUPPORTS_BUFFER_DEVICE_ADDRESS)) {
		deferred_shading_available = deferred_scene_shader.init(p_defines);
	}

	material_storage->shader_set_data_request_function(RendererRD::MaterialStorage::SHADER_TYPE_3D, _create_shader_funcs);
	material_storage->material_set_data_request_function(RendererRD::MaterialStorage::SHADER_TYPE_3D, _create_material_funcs);

	{
		//shader compiler
		ShaderCompiler::DefaultIdentifierActions actions;

		actions.renames["MODEL_MATRIX"] = "read_model_matrix";
		actions.renames["MODEL_NORMAL_MATRIX"] = "model_normal_matrix";
		actions.renames["VIEW_MATRIX"] = "read_view_matrix";
		actions.renames["INV_VIEW_MATRIX"] = "inv_view_matrix";
		actions.renames["PROJECTION_MATRIX"] = "projection_matrix";
		actions.renames["INV_PROJECTION_MATRIX"] = "inv_projection_matrix";
		actions.renames["MODELVIEW_MATRIX"] = "modelview";
		actions.renames["MODELVIEW_NORMAL_MATRIX"] = "modelview_normal";
		actions.renames["MAIN_CAM_INV_VIEW_MATRIX"] = "scene_data.main_cam_inv_view_matrix";

		actions.renames["VERTEX"] = "vertex";
		actions.renames["POSITION"] = "position";
		actions.renames["NORMAL"] = "normal_highp";
		actions.renames["TANGENT"] = "tangent";
		actions.renames["BINORMAL"] = "binormal";
		actions.renames["UV"] = "uv_interp";
		actions.renames["UV2"] = "uv2_interp";
		actions.renames["COLOR"] = "color_interp";
		actions.renames["POINT_SIZE"] = "point_size";
		actions.renames["Z_CLIP_SCALE"] = "z_clip_scale";

		actions.renames["ALPHA_SCISSOR_THRESHOLD"] = "alpha_scissor_threshold";
		actions.renames["ALPHA_HASH_SCALE"] = "alpha_hash_scale";
		actions.renames["ALPHA_ANTIALIASING_EDGE"] = "alpha_antialiasing_edge";
		actions.renames["ALPHA_TEXTURE_COORDINATE"] = "alpha_texture_coordinate";

		//builtins

		actions.renames["EXPOSURE"] = "(1.0 / scene_data_block.data.emissive_exposure_normalization)";
		actions.renames["PI"] = String::num(Math::PI);
		actions.renames["OUTPUT_IS_SRGB"] = "SHADER_IS_SRGB";
		actions.renames["VIEWPORT_SIZE"] = "read_viewport_size";
		actions.renames["IN_SHADOW_PASS"] = "bool(scene_data_block.data.flags & SCENE_DATA_FLAGS_IN_SHADOW_PASS)";

		actions.renames["FRAGCOORD"] = "frag_coord";
		actions.renames["FRONT_FACING"] = "front_facing";
		actions.renames["NORMAL_MAP"] = "normal_map";
		actions.renames["NORMAL_MAP_DEPTH"] = "normal_map_depth";
		actions.renames["BENT_NORMAL_MAP"] = "bent_normal_map";
		actions.renames["ALBEDO"] = "albedo_highp";
		actions.renames["ALPHA"] = "alpha_highp";
		actions.renames["METALLIC"] = "metallic_highp";
		actions.renames["SPECULAR"] = "specular";
		actions.renames["ROUGHNESS"] = "roughness_highp";
		actions.renames["RIM"] = "rim";
		actions.renames["RIM_TINT"] = "rim_tint";
		actions.renames["CLEARCOAT"] = "clearcoat";
		actions.renames["CLEARCOAT_ROUGHNESS"] = "clearcoat_roughness";
		actions.renames["ANISOTROPY"] = "anisotropy";
		actions.renames["ANISOTROPY_FLOW"] = "anisotropy_flow";
		actions.renames["SSS_STRENGTH"] = "sss_strength"; // Ignored (no SSS).
		actions.renames["SSS_TRANSMITTANCE_COLOR"] = "transmittance_color"; // Ignored.
		actions.renames["SSS_TRANSMITTANCE_DEPTH"] = "transmittance_depth"; // Ignored.
		actions.renames["SSS_TRANSMITTANCE_BOOST"] = "transmittance_boost"; // Ignored.
		actions.renames["BACKLIGHT"] = "backlight";
		actions.renames["AO"] = "ao";
		actions.renames["AO_LIGHT_AFFECT"] = "ao_light_affect";
		actions.renames["EMISSION"] = "emission";
		actions.renames["POINT_COORD"] = "point_coord";
		actions.renames["INSTANCE_CUSTOM"] = "instance_custom";
		actions.renames["SCREEN_UV"] = "screen_uv";
		actions.renames["VIEW"] = "view_highp";

		actions.renames["IS_MULTIVIEW"] = "OUTPUT_IS_MULTIVIEW";
		actions.renames["EYE_OFFSET"] = "eye_offset";

		actions.usage_defines["NORMAL"] = "#define NORMAL_USED\n";
		actions.usage_defines["TANGENT"] = "#define TANGENT_USED\n";
		actions.usage_defines["BINORMAL"] = "@TANGENT";
		actions.usage_defines["RIM"] = "#define LIGHT_RIM_USED\n";
		actions.usage_defines["RIM_TINT"] = "@RIM";
		actions.usage_defines["CLEARCOAT"] = "#define LIGHT_CLEARCOAT_USED\n";
		actions.usage_defines["CLEARCOAT_ROUGHNESS"] = "@CLEARCOAT";
		actions.usage_defines["ANISOTROPY"] = "#define LIGHT_ANISOTROPY_USED\n";
		actions.usage_defines["ANISOTROPY_FLOW"] = "@ANISOTROPY";
		actions.usage_defines["AO"] = "#define AO_USED\n";
		actions.usage_defines["AO_LIGHT_AFFECT"] = "#define AO_USED\n";
		actions.usage_defines["UV"] = "#define UV_USED\n";
		actions.usage_defines["UV2"] = "#define UV2_USED\n";
		actions.usage_defines["NORMAL_MAP"] = "#define NORMAL_MAP_USED\n";
		actions.usage_defines["NORMAL_MAP_DEPTH"] = "@NORMAL_MAP";
		actions.usage_defines["BENT_NORMAL_MAP"] = "#define BENT_NORMAL_MAP_USED\n";
		actions.usage_defines["COLOR"] = "#define COLOR_USED\n";
		actions.usage_defines["Z_CLIP_SCALE"] = "#define Z_CLIP_SCALE_USED\n";
		actions.usage_defines["POSITION"] = "#define OVERRIDE_POSITION\n";

		actions.usage_defines["ALPHA_SCISSOR_THRESHOLD"] = "#define ALPHA_SCISSOR_USED\n";
		actions.usage_defines["ALPHA_HASH_SCALE"] = "#define ALPHA_HASH_USED\n";
		actions.usage_defines["ALPHA_ANTIALIASING_EDGE"] = "#define ALPHA_ANTIALIASING_EDGE_USED\n";
		actions.usage_defines["ALPHA_TEXTURE_COORDINATE"] = "@ALPHA_ANTIALIASING_EDGE";

		actions.usage_defines["BACKLIGHT"] = "#define LIGHT_BACKLIGHT_USED\n";

		actions.usage_defines["MODEL_MATRIX"] = "#define MODEL_MATRIX_USED\n";

		actions.usage_defines["POINT_SIZE"] = "#define POINT_SIZE_USED\n";
		actions.usage_defines["POINT_COORD"] = "#define POINT_COORD_USED\n";

		actions.render_mode_defines["cull_front"] = "#define DO_SIDE_CHECK\n";
		actions.render_mode_defines["cull_disabled"] = "#define DO_SIDE_CHECK\n";
		actions.render_mode_defines["depth_prepass_alpha"] = "#define USE_OPAQUE_PREPASS\n";

		bool force_lambert = GLOBAL_GET("rendering/shading/overrides/force_lambert_over_burley");

		if (!force_lambert) {
			actions.render_mode_defines["diffuse_burley"] = "#define DIFFUSE_BURLEY\n";
		}

		actions.render_mode_defines["diffuse_lambert_wrap"] = "#define DIFFUSE_LAMBERT_WRAP\n";
		actions.render_mode_defines["diffuse_toon"] = "#define DIFFUSE_TOON\n";

		actions.render_mode_defines["specular_schlick_ggx"] = "#define SPECULAR_SCHLICK_GGX\n";

		actions.render_mode_defines["specular_toon"] = "#define SPECULAR_TOON\n";
		actions.render_mode_defines["specular_disabled"] = "#define SPECULAR_DISABLED\n";
		actions.render_mode_defines["shadows_disabled"] = "#define SHADOWS_DISABLED\n";
		actions.render_mode_defines["ambient_light_disabled"] = "#define AMBIENT_LIGHT_DISABLED\n";
		actions.render_mode_defines["shadow_to_opacity"] = "#define USE_SHADOW_TO_OPACITY\n";
		actions.render_mode_defines["unshaded"] = "#define MODE_UNSHADED\n";

		actions.render_mode_defines["specular_occlusion_disabled"] = "#define SPECULAR_OCCLUSION_DISABLED\n";

		actions.base_texture_binding_index = 1;
		actions.texture_layout_set = RenderVsDeferredClustered::MATERIAL_UNIFORM_SET;
		actions.base_uniform_string = "material.";
		actions.base_varying_index = 15;

		actions.default_filter = ShaderLanguage::FILTER_LINEAR_MIPMAP;
		actions.default_repeat = ShaderLanguage::REPEAT_ENABLE;
		actions.global_buffer_array_variable = "global_shader_uniforms.data";

		compiler.initialize(actions);
	}

	{
		//default material and shader
		default_shader = material_storage->shader_allocate();
		material_storage->shader_initialize(default_shader);
		material_storage->shader_set_code(default_shader, R"(
// Default 3D material shader (VS Deferred Clustered).

shader_type spatial;

void vertex() {
	ROUGHNESS = 0.8;
}

void fragment() {
	ALBEDO = vec3(0.6);
	ROUGHNESS = 0.8;
	METALLIC = 0.2;
}
)");
		default_material = material_storage->material_allocate();
		material_storage->material_initialize(default_material);
		material_storage->material_set_shader(default_material, default_shader);

		MaterialData *md = static_cast<MaterialData *>(material_storage->material_get_data(default_material, RendererRD::MaterialStorage::SHADER_TYPE_3D));
		default_shader_rd = md->shader_data->get_shader_variant(PIPELINE_VERSION_COLOR_PASS);
	}

	{
		default_vec4_xform_buffer = RD::get_singleton()->storage_buffer_create(256);
		Vector<RD::Uniform> uniforms;
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_STORAGE_BUFFER;
		u.append_id(default_vec4_xform_buffer);
		u.binding = 0;
		uniforms.push_back(u);

		default_vec4_xform_uniform_set = RD::get_singleton()->uniform_set_create(uniforms, default_shader_rd, RenderVsDeferredClustered::TRANSFORMS_UNIFORM_SET);
		if (deferred_shading_available) {
			deferred_scene_shader.duplicate_forward_uniforms(default_vec4_xform_buffer);
		}
	}
	{
		RD::SamplerState sampler;
		sampler.mag_filter = RD::SAMPLER_FILTER_LINEAR;
		sampler.min_filter = RD::SAMPLER_FILTER_LINEAR;
		sampler.enable_compare = true;
		sampler.compare_op = RD::COMPARE_OP_GREATER;
		shadow_sampler = RD::get_singleton()->sampler_create(sampler);
	}
}

uint32_t SceneShaderVsDeferredClustered::get_pipeline_compilations(RSE::PipelineSource p_source) {
	MutexLock lock(SceneShaderVsDeferredClustered::singleton_mutex);
	return pipeline_compilations[p_source];
}
