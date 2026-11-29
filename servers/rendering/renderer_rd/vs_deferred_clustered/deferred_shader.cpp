#include "deferred_shader.h"

#include "servers/rendering/renderer_rd/vs_deferred_clustered/render_vs_deferred_clustered.h"
#include "servers/rendering/rendering_device.h"

using namespace RendererSceneRenderImplementation;

bool DeferredShader::init(const String &p_defines) {
	Vector<String> modes;
	modes.push_back("");

	Vector<uint64_t> dynamic_buffers;
	dynamic_buffers.push_back(ShaderRD::DynamicBuffer::encode(RenderVsDeferredClustered::RENDER_PASS_UNIFORM_SET, 2));
	const String defines = p_defines + "\n#define DEFERRED_LOCAL_SIZE " + itos(RendererRD::VisibilityPreprocessor::RECONSTRUCT_LOCAL_SIZE) + "\n";
	shader.initialize(modes, defines, Vector<RD::PipelineImmutableSampler>(), dynamic_buffers);

	shader_version = shader.version_create();
	shader_rd = shader.version_get_shader(shader_version, 0);
	ERR_FAIL_COND_V(shader_rd.is_null(), false);
	return true;
}

DeferredShader::~DeferredShader() {
	if (default_vec4_xform_uniform_set.is_valid() && RD::get_singleton()->uniform_set_is_valid(default_vec4_xform_uniform_set)) {
		RD::get_singleton()->free_rid(default_vec4_xform_uniform_set);
	}
	shader.version_free(shader_version);
}

void RendererSceneRenderImplementation::DeferredShader::duplicate_forward_uniforms(RID p_default_vec4_xform_buffer) {
	Vector<RD::Uniform> uniforms;
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, p_default_vec4_xform_buffer));
	default_vec4_xform_uniform_set = RD::get_singleton()->uniform_set_create(uniforms, shader_rd, RenderVsDeferredClustered::TRANSFORMS_UNIFORM_SET);
}
