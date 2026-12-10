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

	RID get_shader_rd() const { return shader_rd; }
	DeferredShadingPassShaderRD *get_shader() { return &shader; }

	RID get_lighting_shader_rd() const { return lighting_shader_rd; }
	RID get_lighting_pipeline() const { return lighting_pipeline; }

	RID default_vec4_xform_uniform_set;

private:
	// Texturing (material) pass: one version per material (version_set_compute_code), this one has no material code.
	DeferredShadingPassShaderRD shader;
	RID shader_version;
	RID shader_rd;

	// Lighting pass: same template with DEFERRED_PASS_LIGHTING, material independent, a single version without material code.
	// e.g. one dispatch of lighting uber shader
	DeferredShadingPassShaderRD lighting_shader;
	RID lighting_version;
	RID lighting_shader_rd;
	RID lighting_pipeline;
};

} //namespace RendererSceneRenderImplementation
