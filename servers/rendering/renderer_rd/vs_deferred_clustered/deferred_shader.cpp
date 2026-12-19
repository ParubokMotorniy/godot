#include "deferred_shader.h"

#include "servers/rendering/renderer_rd/vs_deferred_clustered/render_vs_deferred_clustered.h"
#include "servers/rendering/rendering_device.h"

using namespace RendererSceneRenderImplementation;

bool DeferredShader::init(const String &p_defines) {
	Vector<uint64_t> dynamic_buffers;
	dynamic_buffers.push_back(ShaderRD::DynamicBuffer::encode(RenderVsDeferredClustered::RENDER_PASS_UNIFORM_SET, 2));
	const String defines = p_defines + "\n#define DEFERRED_LOCAL_SIZE " + itos(RendererRD::DeferredShadingPreprocessor::RECONSTRUCT_LOCAL_SIZE) + "\n";
	
	{
		Vector<String> modes;
		modes.push_back("\n#define DEFERRED_PASS_TEXTURING\n");

		texturing_shader.initialize(modes, defines, Vector<RD::PipelineImmutableSampler>(), dynamic_buffers);

		texturing_shader_version = texturing_shader.version_create();
		texturing_shader_rd = texturing_shader.version_get_shader(texturing_shader_version, 0);
		ERR_FAIL_COND_V(texturing_shader_rd.is_null(), false);
	}

	{
		Vector<String> lighting_modes;
		lighting_modes.push_back("\n#define DEFERRED_PASS_LIGHTING\n");
		lighting_shader.initialize(lighting_modes, defines, Vector<RD::PipelineImmutableSampler>(), dynamic_buffers);

		lighting_version = lighting_shader.version_create();
		lighting_shader_rd = lighting_shader.version_get_shader(lighting_version, 0);
		ERR_FAIL_COND_V(lighting_shader_rd.is_null(), false);
	}
	return true;
}

DeferredShader::~DeferredShader() {
	if (default_vec4_xform_uniform_set.is_valid() && RD::get_singleton()->uniform_set_is_valid(default_vec4_xform_uniform_set)) {
		RD::get_singleton()->free_rid(default_vec4_xform_uniform_set);
	}
	lighting_shader.version_free(lighting_version);
	texturing_shader.version_free(texturing_shader_version);
}

void RendererSceneRenderImplementation::DeferredShader::duplicate_forward_uniforms(RID p_default_vec4_xform_buffer) {
	Vector<RD::Uniform> uniforms;
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, p_default_vec4_xform_buffer));
	default_vec4_xform_uniform_set = RD::get_singleton()->uniform_set_create(uniforms, texturing_shader_rd, RenderVsDeferredClustered::TRANSFORMS_UNIFORM_SET);
}
