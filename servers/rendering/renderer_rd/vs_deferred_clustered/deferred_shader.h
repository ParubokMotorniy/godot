#pragma once

#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/pipeline_hash_map_rd.h"
#include "servers/rendering/renderer_rd/shaders/vs_deferred_clustered/deferred_shading_pass.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/rendering_server_types.h"
#include "servers/rendering/shader_compiler.h"

namespace RendererSceneRenderImplementation {

class DeferredShader {
public:
	~DeferredShader();

	bool init(const String &p_defines);
	void duplicate_forward_uniforms(RID p_default_vec4_xform_buffer);

	RID get_texturing_shader_rd() const { return texturing_shader_rd; }
	DeferredShadingPassShaderRD *get_texturing_shader() { return &texturing_shader; }

	RID get_lighting_shader_rd() const { return lighting_shader_rd; }
	DeferredShadingPassShaderRD *get_lighting_shader() { return &lighting_shader; }

	RID default_vec4_xform_uniform_set;

private:
	// Texturing (material) pass: one version per material (version_set_compute_code), this one has no material code.
	DeferredShadingPassShaderRD texturing_shader;
	RID texturing_shader_version;
	RID texturing_shader_rd;

	// Lighting pass: same template with DEFERRED_PASS_LIGHTING, one version per material shader for its feature defines
	// (no user code in it). This one has none and only provides the uniform set layouts.
	DeferredShadingPassShaderRD lighting_shader;
	RID lighting_version;
	RID lighting_shader_rd;
};

} //namespace RendererSceneRenderImplementation
