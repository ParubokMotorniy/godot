#[compute]

#version 450

#VERSION_DEFINES

// Classifies the pixels of the visibility buffer by material slot, slot(pixel) = draw_records[payload.y >> 16].material_slot.
// Variants (VisibilityPreprocessor::SortMode), must be run in this order, each in its own compute list:
//   MODE_COUNT:          one thread per pixel, slot_counts[slot] += 1 for every covered pixel.
//   MODE_DISPATCH_ARGS:  one thread per slot, dispatch_args[slot] = { ceil(count / RECONSTRUCT_LOCAL_SIZE), 1, 1 }.
//   MODE_PREFIX_SUM:     a single workgroup, slot_offsets = exclusive prefix sum of slot_counts.
//   MODE_PREFIX_SUM_GEOM: one thread per slot, geometry_offsets[bin] = exclusive prefix sum of the slot's geometry_counts,
//                        relative to the slot's range. bin = slot * geometry_count + geometry_idx.
//   MODE_SORT_PIXELS:    one thread per pixel, writes the pixel into
//                        pixel_list[slot_offsets[slot] + geometry_offsets[bin] + cursor[bin]], so that a slot's range
//                        consists of contiguous runs of one geometry record each (no padding between runs at the moment).
// slot_counts and slot_offsets stay valid afterwards: the deferred shading pass reads them.
// RECONSTRUCT_LOCAL_SIZE comes from VisibilityPreprocessor::RECONSTRUCT_LOCAL_SIZE.

//TODO: figure out if I need to account for triangle clipping against NDC frustrum

#include "deferred_records_inc.glsl"

layout(push_constant, std430) uniform Params {
	uvec2 screen_size;
	uint slot_count; // Number of material slots.
	uint draw_record_count; // Number of entries in draw_records.
	uint geometry_count; // Number of geometry records, the stride of the per-(slot, geometry) tables.
	uint pad0;
	uint pad1;
	uint pad2;
}
params;

// Row stride of the per-(slot, geometry) tables: one entry per geometry record plus one for the misaligned-pixels bin.
#define GEOM_STRIDE (params.geometry_count + 1u)

#if defined(MODE_COUNT) || defined(MODE_DISPATCH_ARGS) || defined(MODE_PREFIX_SUM)
layout(set = 0, binding = 0, std430) restrict
#if !defined(MODE_COUNT)
		readonly
#endif
		buffer SlotCounts {
	uint data[];
}
slot_counts;
#endif

#if defined(MODE_COUNT) || defined(MODE_SORT_PIXELS)
layout(set = 0, binding = 1) uniform usampler2D visibility_buffer;

layout(set = 0, binding = 2, std430) restrict readonly buffer DrawRecords {
	DrawRecord data[];
}
draw_records;

// Returns the material slot and geometry record of a pixel, or uvec2(0xFFFFFFFF) if it is empty.
uvec2 pixel_slot_and_geom(uvec2 p_pixel) {
	uvec2 payload = texelFetch(visibility_buffer, ivec2(p_pixel), 0).xy;
	if (payload.x == 0u) {
		return uvec2(0xFFFFFFFFu); // Primitive is invalid, and so is the visbuffer entry.
	}
	uint group = payload.y >> 16u;
	if (group >= params.draw_record_count) {
		return uvec2(0xFFFFFFFFu);
	}
	uint slot = draw_records.data[group].material_slot;

	uint geom_idx = draw_records.data[group].geometry_idx;
	if (slot >= params.slot_count || geom_idx >= params.geometry_count) {
		return uvec2(0xFFFFFFFFu);
	}

	return uvec2(slot, geom_idx);
}
#endif

#if defined(MODE_PREFIX_SUM) || defined(MODE_SORT_PIXELS)
layout(set = 0, binding = 4, std430) restrict
#if defined(MODE_SORT_PIXELS)
		readonly
#endif
		buffer SlotOffsets {
	uint data[];
}
slot_offsets;
#endif

// The per-(slot, geometry) tables are dense: geometry_count x slot_count entries.
//TODO: currently assumes worst-case size: num(geom_records)xnum(slots)
#if defined(MODE_COUNT) || defined(MODE_PREFIX_SUM_GEOM) || defined(MODE_SORT_PIXELS)
layout(set = 0, binding = 7, std430) buffer GeometryCounts {
	uint data[];
}
geometry_counts;
#endif

#if defined(MODE_PREFIX_SUM_GEOM) || defined(MODE_SORT_PIXELS)
layout(set = 0, binding = 8, std430) restrict
#if defined(MODE_SORT_PIXELS)
		readonly
#endif
		buffer GeometryOffsets {
	uint data[];
}
geometry_offsets;
#endif

#ifdef MODE_COUNT

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

void main() {
	uvec2 pixel = gl_GlobalInvocationID.xy;
	if (any(greaterThanEqual(pixel, params.screen_size))) {
		return;
	}

	uvec2 slot_and_geom = pixel_slot_and_geom(pixel);
	if (slot_and_geom != uvec2(0xFFFFFFFFu)) {
		atomicAdd(slot_counts.data[slot_and_geom.x], 1u);
		atomicAdd(geometry_counts.data[slot_and_geom.x * GEOM_STRIDE + slot_and_geom.y], 1u);
	}
}

#endif

#ifdef MODE_DISPATCH_ARGS

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

// Tightly packed DispatchIndirectCommand {x, y, z} per slot.
layout(set = 0, binding = 3, std430) restrict writeonly buffer DispatchArgs {
	uint data[];
}
dispatch_args;

void main() {
	uint slot = gl_GlobalInvocationID.x;
	if (slot >= params.slot_count) {
		return;
	}

	dispatch_args.data[slot * 3u + 0u] = (slot_counts.data[slot] + RECONSTRUCT_LOCAL_SIZE - 1u) / RECONSTRUCT_LOCAL_SIZE;
	dispatch_args.data[slot * 3u + 1u] = 1u;
	dispatch_args.data[slot * 3u + 2u] = 1u;
}

#endif

#ifdef MODE_PREFIX_SUM

// Dispatched as a single workgroup: scans the slots in chunks of PREFIX_SUM_SIZE (Hillis-Steele in shared memory)
// and carries the running total between chunks. The slot count is expected to be small (unique materials on screen).
#define PREFIX_SUM_SIZE 256u

layout(local_size_x = 256, local_size_y = 1, local_size_z = 1) in;

shared uint scan[PREFIX_SUM_SIZE];

void main() {
	uint tid = gl_LocalInvocationID.x;
	uint carry = 0u;

	for (uint base = 0u; base < params.slot_count; base += PREFIX_SUM_SIZE) {
		uint slot = base + tid;
		uint count = slot < params.slot_count ? slot_counts.data[slot] : 0u;
		scan[tid] = count;
		barrier();

		for (uint stride = 1u; stride < PREFIX_SUM_SIZE; stride <<= 1u) {
			uint add = tid >= stride ? scan[tid - stride] : 0u;
			barrier();
			scan[tid] += add;
			barrier();
		}

		if (slot < params.slot_count) {
			slot_offsets.data[slot] = carry + scan[tid] - count;
		}
		carry += scan[PREFIX_SUM_SIZE - 1u];
		barrier();
	}
}

#endif

#ifdef MODE_PREFIX_SUM_GEOM

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

void main() {
	uint slot = gl_GlobalInvocationID.x;
	if (slot >= params.slot_count) {
		return;
	}

	uint pixelDiscardThreshold = uint(floor(float(RECONSTRUCT_LOCAL_SIZE) * 0.1));

	uint row = slot * GEOM_STRIDE;
	uint offset = 0u;
	for (uint geom = 0u; geom < params.geometry_count; geom++) {
		geometry_offsets.data[row + geom] = offset;

		uint offsetStep = geometry_counts.data[row + geom];
		uint shadeGroupRemainder = (offset + offsetStep) % 	RECONSTRUCT_LOCAL_SIZE; 
		if( shadeGroupRemainder > pixelDiscardThreshold)
		{
			offset += geometry_counts.data[row + geom];
		}else
		{
			offset += offsetStep - shadeGroupRemainder;
			geometry_counts.data[row + geom] -= shadeGroupRemainder;
		}
	}
	// The misaligned-pixels bin starts where the last aligned run ends.
	geometry_offsets.data[row + params.geometry_count] = offset;
}

#endif

#ifdef MODE_SORT_PIXELS

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

//TODO: currently assumes worst-case size: num(geom_records)xnum(slots)
layout(set = 0, binding = 5, std430) restrict buffer SlotCursors {
	uint data[];
}
slot_cursors;

layout(set = 0, binding = 6, std430) restrict writeonly buffer PixelList {
	uvec2 data[];
}
pixel_list;

void main() {
	uvec2 pixel = gl_GlobalInvocationID.xy;
	if (any(greaterThanEqual(pixel, params.screen_size))) {
		return;
	}

	uvec2 slot_and_geom = pixel_slot_and_geom(pixel);
	if (slot_and_geom != uvec2(0xFFFFFFFFu))
	{
		uint slot = slot_and_geom.x;
		uint slot_offset = slot * GEOM_STRIDE;
		uint bin = slot_offset + slot_and_geom.y;

		uint cursor_offset = atomicAdd(slot_cursors.data[bin], 1u);
		if (cursor_offset < geometry_counts.data[bin])
		{
			pixel_list.data[slot_offsets.data[slot] + geometry_offsets.data[bin] + cursor_offset] = pixel;
		}
		else
		{
			uint trashPixelsOffset = geometry_offsets.data[slot_offset + params.geometry_count];
			uint trashPixelListPosition = atomicAdd(slot_cursors.data[slot_offset + params.geometry_count], 1u);
			pixel_list.data[slot_offsets.data[slot] + trashPixelsOffset + trashPixelListPosition] = pixel;
		}
	}
}

#endif
