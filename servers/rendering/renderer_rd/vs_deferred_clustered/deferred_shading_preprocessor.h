#pragma once

#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/shaders/vs_deferred_clustered/deferred_shading_preprocessing_passes.glsl.gen.h"

namespace RendererRD {

class DeferredShadingPreprocessor {
public:
	DeferredShadingPreprocessor();
	~DeferredShadingPreprocessor();

	// sort_texturing_pixels() classifies the pixels of the visibility buffer by material slot
	// (pixel -> draw group -> DrawRecord.material_slot):
	//   1. clear slot_counts, geom_counts and lighting_tile_counts (the latter is filled by the texturing pass),
	//   2. SORT_MODE_COUNT: slot_counts[slot(pixel)] += 1 and geom_counts[slot, geometry(pixel)] += 1 for every covered pixel,
	//   3. SORT_MODE_DISPATCH_ARGS: dispatch_args[slot] = { ceil(count / RECONSTRUCT_LOCAL_SIZE), 1, 1 },
	//   4. SORT_MODE_PREFIX_SUM: slot_offsets = exclusive prefix sum of slot_counts (single workgroup),
	//   5. SORT_MODE_PREFIX_SUM_GEOM: geom_offsets = per-slot exclusive prefix sum of geom_counts (relative to the slot),
	//   6. SORT_MODE_SORT_PIXELS: write pixel coordinates into the slot's range [offset, offset + count) of the pixel list,
	//      grouped by geometry record.
	// slot_counts / slot_offsets / dispatch_args / pixel_list are the inputs of the texturing pass.
	//
	// sort_lighting_pixels() runs after the texturing pass and rebuilds pixel_list, binned by lighting slot and, within a
	// slot, by light cluster tile:
	//   1. SORT_MODE_LIGHTING_TILE_PREFIX_SUM: lighting_tile_offsets (relative to the slot) and lighting_slot_counts from
	//      lighting_tile_counts,
	//   2. SORT_MODE_DISPATCH_ARGS and SORT_MODE_PREFIX_SUM over lighting_slot_counts,
	//   3. SORT_MODE_LIGHTING_SORT_PIXELS: write the shaded pixels into their (slot, tile) range, lighting_tile_offsets
	//      are the cursors.
	// lighting_slot_counts / lighting_slot_offsets / lighting_dispatch_args / pixel_list are the inputs of the lighting pass.

	struct SortBuffers {
		RID slot_counts_buffer;
		RID slot_offsets_buffer;
		RID geom_counts_buffer;
		RID geom_offsets_buffer;
		RID dispatch_args_buffer;
		RID pixel_list_buffer;
		RID lighting_slot_counts_buffer;
		RID lighting_slot_offsets_buffer;
		RID lighting_dispatch_args_buffer;
		RID lighting_tile_counts_buffer;
		RID lighting_tile_offsets_buffer;

		uint32_t pixel_capacity = 0;

		uint32_t slot_capacity = 0;
		uint32_t geom_capacity = 0;
		uint32_t lighting_slot_capacity = 0;
		uint32_t lighting_tile_capacity = 0;

		uint32_t slot_count = 0;
		uint32_t geom_count = 0;
		uint32_t lighting_slot_count = 0;

		// Light cluster tile grid.
		uint32_t lighting_tile_count = 0;
		uint32_t lighting_tiles_x = 0;
		uint32_t lighting_tile_shift = 0;
	};

	void sort_allocate_buffers(SortBuffers &p_buffers, const Size2i &p_size, uint32_t p_slot_count, uint32_t geom_rec_count, uint32_t p_lighting_slot_count, uint32_t p_cluster_size);
	static void sort_free_buffers(SortBuffers &p_buffers);
	void sort_texturing_pixels(const SortBuffers &p_buffers, RID p_visibility_buffer, RID p_draw_records, uint32_t p_draw_record_count, const Size2i &p_size);
	void sort_lighting_pixels(const SortBuffers &p_buffers, RID p_visibility_buffer, RID p_draw_records, RID p_flags, const Size2i &p_size);

	// Work group size of the deferred shading kernel, one thread per pixel list entry.
	static constexpr uint32_t RECONSTRUCT_LOCAL_SIZE = 64;
	// Bytes per slot in the dispatch argument buffer (DispatchIndirectCommand).
	static constexpr uint32_t DISPATCH_ARGS_STRIDE = 3 * sizeof(uint32_t);

private:
	enum SortMode {
		SORT_MODE_COUNT,
		SORT_MODE_DISPATCH_ARGS,
		SORT_MODE_PREFIX_SUM,
		SORT_MODE_SORT_PIXELS,
		SORT_MODE_PREFIX_SUM_GEOM,
		SORT_MODE_LIGHTING_SORT_PIXELS,
		SORT_MODE_LIGHTING_TILE_PREFIX_SUM,
		SORT_MODE_MAX
	};

	struct SortPushConstant {
		uint32_t screen_size[2];
		uint32_t slot_count;
		uint32_t draw_record_count;
		uint32_t geometry_count;
		uint32_t tile_count;
		uint32_t tile_shift;
		uint32_t tiles_x;
	};

	struct SortPass {
		DeferredShadingPreprocessingPassesShaderRD shader;
		RID shader_version;
		PipelineDeferredRD pipelines[SORT_MODE_MAX];
	} sort_pass;
};

} //namespace RendererRD
