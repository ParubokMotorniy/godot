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
	DeferredShader(const String &p_defines);
	~DeferredShader();

	void duplicate_forward_uniforms(RID p_default_vec4_xform_buffer);

	RID get_shader_rd() const { return shader_rd; }
	DeferredShadingPassShaderRD *get_shader() { return &shader; }

	RID default_vec4_xform_uniform_set;

private:
	DeferredShadingPassShaderRD shader;
	RID shader_version;
	RID shader_rd;
};

} //namespace RendererSceneRenderImplementation
