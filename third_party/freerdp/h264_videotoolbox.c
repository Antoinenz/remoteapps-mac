/**
 * H.264 decoding with Apple VideoToolbox (hardware), for remoteapps.
 *
 * A FreeRDP H.264 subsystem like h264_openh264.c: Decompress() takes one Annex B access unit
 * and returns the decoded picture as I420 planes in h264->pYUVData; FreeRDP then converts it
 * to RGB as usual. Registered ahead of OpenH264, which stays as the fallback when Init fails
 * (no hardware decoder) or when encoding.
 *
 * Copyright (c) 2026 Antoine Rossi. Licensed under the Apache License, Version 2.0, like FreeRDP.
 */

#include <freerdp/config.h>

#include <winpr/wlog.h>
#include <freerdp/log.h>
#include <freerdp/codec/h264.h>

#include <stdlib.h>

#include <VideoToolbox/VideoToolbox.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>

#include "h264.h"

typedef struct
{
	VTDecompressionSessionRef session;
	CMVideoFormatDescriptionRef format;
	/* Parameter sets the session was made for; a change (new size) means a new session. */
	BYTE* sps;
	size_t spsSize;
	BYTE* pps;
	size_t ppsSize;
	/* The picture handed to FreeRDP stays locked until the next one replaces it. */
	CVPixelBufferRef decoded;
	CVPixelBufferRef shown;
	OSStatus lastStatus;
	/* Scratch buffer for the length-prefixed (AVCC) copy of the access unit. */
	BYTE* avcc;
	size_t avccCapacity;
} H264_CONTEXT_VT;

static void vt_output(void* refcon, WINPR_ATTR_UNUSED void* frameRefcon, OSStatus status,
                      WINPR_ATTR_UNUSED VTDecodeInfoFlags flags, CVImageBufferRef image,
                      WINPR_ATTR_UNUSED CMTime pts, WINPR_ATTR_UNUSED CMTime duration)
{
	H264_CONTEXT_VT* sys = refcon;
	sys->lastStatus = status;
	if (status != noErr || !image)
		return;
	if (sys->decoded)
		CVPixelBufferRelease(sys->decoded);
	sys->decoded = CVPixelBufferRetain(image);
}

static void vt_release_session(H264_CONTEXT_VT* sys)
{
	if (sys->session)
	{
		VTDecompressionSessionWaitForAsynchronousFrames(sys->session);
		VTDecompressionSessionInvalidate(sys->session);
		CFRelease(sys->session);
		sys->session = NULL;
	}
	if (sys->format)
	{
		CFRelease(sys->format);
		sys->format = NULL;
	}
}

static BOOL vt_same(const BYTE* a, size_t aSize, const BYTE* b, size_t bSize)
{
	return a && b && aSize == bSize && memcmp(a, b, aSize) == 0;
}

static BOOL vt_keep(BYTE** dst, size_t* dstSize, const BYTE* src, size_t size)
{
	BYTE* copy = malloc(size);
	if (!copy)
		return FALSE;
	memcpy(copy, src, size);
	free(*dst);
	*dst = copy;
	*dstSize = size;
	return TRUE;
}

static BOOL vt_create_session(H264_CONTEXT* h264, H264_CONTEXT_VT* sys)
{
	vt_release_session(sys);
	const uint8_t* sets[2] = { sys->sps, sys->pps };
	const size_t sizes[2] = { sys->spsSize, sys->ppsSize };
	OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
	    kCFAllocatorDefault, 2, sets, sizes, 4, &sys->format);
	if (status != noErr)
	{
		WLog_Print(h264->log, WLOG_ERROR, "VideoToolbox: bad parameter sets (%d)", (int)status);
		return FALSE;
	}

	/* I420 output: the layout FreeRDP's YUV to RGB conversion expects. */
	int32_t pixelFormat = kCVPixelFormatType_420YpCbCr8Planar;
	CFNumberRef format = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixelFormat);
	const void* keys[] = { kCVPixelBufferPixelFormatTypeKey };
	const void* values[] = { format };
	CFDictionaryRef attributes =
	    CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
	                       &kCFTypeDictionaryValueCallBacks);
	CFRelease(format);

	const void* specKeys[] = { kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder };
	const void* specValues[] = { kCFBooleanTrue };
	CFDictionaryRef spec =
	    CFDictionaryCreate(kCFAllocatorDefault, specKeys, specValues, 1,
	                       &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

	VTDecompressionOutputCallbackRecord callback = { vt_output, sys };
	status = VTDecompressionSessionCreate(kCFAllocatorDefault, sys->format, spec, attributes,
	                                      &callback, &sys->session);
	CFRelease(spec);
	CFRelease(attributes);
	if (status != noErr)
	{
		WLog_Print(h264->log, WLOG_ERROR, "VideoToolbox: no decoder session (%d)", (int)status);
		sys->session = NULL;
		return FALSE;
	}
	/* Remote desktop frames must show as soon as they are decoded. */
	VTSessionSetProperty(sys->session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
	return TRUE;
}

/* Finds the next Annex B start code at or after pos; returns the index of the NAL's first byte. */
static size_t vt_next_nal(const BYTE* data, size_t size, size_t pos, size_t* startCodeAt)
{
	for (size_t i = pos; i + 3 <= size; i++)
	{
		if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1)
		{
			*startCodeAt = (i > 0 && data[i - 1] == 0) ? i - 1 : i;
			return i + 3;
		}
	}
	*startCodeAt = size;
	return size;
}

static int vt_decompress(H264_CONTEXT* WINPR_RESTRICT h264, const BYTE* WINPR_RESTRICT pSrcData,
                         UINT32 SrcSize)
{
	H264_CONTEXT_VT* sys = h264->pSystemData;
	if (!sys || !pSrcData || SrcSize == 0)
		return -2001;

	/* Room for every NAL with a 4-byte length instead of a 3- or 4-byte start code. */
	const size_t need = (size_t)SrcSize * 2 + 16;
	if (sys->avccCapacity < need)
	{
		BYTE* grown = realloc(sys->avcc, need);
		if (!grown)
			return -2001;
		sys->avcc = grown;
		sys->avccCapacity = need;
	}

	size_t out = 0;
	BOOL newSets = FALSE;
	size_t start = 0;
	size_t nal = vt_next_nal(pSrcData, SrcSize, 0, &start);
	while (nal < SrcSize)
	{
		size_t nextStart = 0;
		const size_t next = vt_next_nal(pSrcData, SrcSize, nal, &nextStart);
		size_t end = nextStart;
		while (end > nal && pSrcData[end - 1] == 0) /* trailing zero bytes belong to no NAL */
			end--;
		const size_t length = end - nal;
		if (length > 0)
		{
			const BYTE type = pSrcData[nal] & 0x1F;
			if (type == 7)
			{
				if (!vt_same(sys->sps, sys->spsSize, &pSrcData[nal], length))
				{
					if (!vt_keep(&sys->sps, &sys->spsSize, &pSrcData[nal], length))
						return -2001;
					newSets = TRUE;
				}
			}
			else if (type == 8)
			{
				if (!vt_same(sys->pps, sys->ppsSize, &pSrcData[nal], length))
				{
					if (!vt_keep(&sys->pps, &sys->ppsSize, &pSrcData[nal], length))
						return -2001;
					newSets = TRUE;
				}
			}
			else if (type != 9) /* access unit delimiters are not needed */
			{
				sys->avcc[out++] = (BYTE)(length >> 24);
				sys->avcc[out++] = (BYTE)(length >> 16);
				sys->avcc[out++] = (BYTE)(length >> 8);
				sys->avcc[out++] = (BYTE)length;
				memcpy(&sys->avcc[out], &pSrcData[nal], length);
				out += length;
			}
		}
		nal = next;
	}

	if ((newSets || !sys->session) && sys->sps && sys->pps)
	{
		if (!vt_create_session(h264, sys))
			return -2002;
	}
	if (!sys->session || out == 0)
		return 0; /* parameter sets only, or nothing decodable yet */

	CMBlockBufferRef block = NULL;
	OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, sys->avcc, out,
	                                                     kCFAllocatorNull, NULL, 0, out, 0, &block);
	if (status != noErr)
		return -2003;
	CMSampleBufferRef sample = NULL;
	const size_t sampleSize = out;
	status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, sys->format, 1, 0, NULL, 1,
	                                   &sampleSize, &sample);
	CFRelease(block);
	if (status != noErr)
		return -2003;

	sys->lastStatus = noErr;
	VTDecodeInfoFlags info = 0;
	status = VTDecompressionSessionDecodeFrame(sys->session, sample, 0, NULL, &info);
	CFRelease(sample);
	VTDecompressionSessionWaitForAsynchronousFrames(sys->session);
	if (status == kVTInvalidSessionErr)
	{
		/* The GPU reset or the Mac slept: start again with the next parameter sets. */
		vt_release_session(sys);
		return -2004;
	}
	if (status != noErr || sys->lastStatus != noErr || !sys->decoded)
	{
		WLog_Print(h264->log, WLOG_WARN, "VideoToolbox: decode failed (%d/%d)", (int)status,
		           (int)sys->lastStatus);
		return -2004;
	}

	/* Hand the planes to FreeRDP; they stay valid until the next frame. */
	if (sys->shown)
	{
		CVPixelBufferUnlockBaseAddress(sys->shown, kCVPixelBufferLock_ReadOnly);
		CVPixelBufferRelease(sys->shown);
	}
	sys->shown = sys->decoded;
	sys->decoded = NULL;
	CVPixelBufferRef buffer = sys->shown;
	if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess ||
	    CVPixelBufferGetPlaneCount(buffer) != 3)
		return -2005;
	for (size_t i = 0; i < 3; i++)
	{
		h264->pYUVData[i] = CVPixelBufferGetBaseAddressOfPlane(buffer, i);
		h264->iStride[i] = (UINT32)CVPixelBufferGetBytesPerRowOfPlane(buffer, i);
	}
	h264->YUVWidth = (UINT32)CVPixelBufferGetWidth(buffer);
	h264->YUVHeight = (UINT32)CVPixelBufferGetHeight(buffer);
	return 1;
}

static int vt_compress(WINPR_ATTR_UNUSED H264_CONTEXT* WINPR_RESTRICT h264,
                       WINPR_ATTR_UNUSED const BYTE** WINPR_RESTRICT pSrcYuv,
                       WINPR_ATTR_UNUSED const UINT32* WINPR_RESTRICT pStride,
                       WINPR_ATTR_UNUSED BYTE** WINPR_RESTRICT ppDstData,
                       WINPR_ATTR_UNUSED UINT32* WINPR_RESTRICT pDstSize)
{
	return -1;
}

static void vt_uninit(H264_CONTEXT* h264)
{
	H264_CONTEXT_VT* sys = h264->pSystemData;
	if (!sys)
		return;
	vt_release_session(sys);
	if (sys->decoded)
		CVPixelBufferRelease(sys->decoded);
	if (sys->shown)
	{
		CVPixelBufferUnlockBaseAddress(sys->shown, kCVPixelBufferLock_ReadOnly);
		CVPixelBufferRelease(sys->shown);
	}
	free(sys->sps);
	free(sys->pps);
	free(sys->avcc);
	free(sys);
	h264->pSystemData = NULL;
	h264->numSystemData = 0;
	/* The planes belonged to the released pixel buffer. */
	h264->pYUVData[0] = h264->pYUVData[1] = h264->pYUVData[2] = NULL;
}

static BOOL vt_init(H264_CONTEXT* h264)
{
	/* Decoding only, and only where the Mac has a hardware H.264 decoder. */
	if (h264->Compressor || !VTIsHardwareDecodeSupported(kCMVideoCodecType_H264))
		return FALSE;
	/* Escape hatch for comparing against OpenH264 or working around a decoder problem. */
	if (getenv("REMOTEAPPS_NO_VIDEOTOOLBOX"))
		return FALSE;
	H264_CONTEXT_VT* sys = calloc(1, sizeof(H264_CONTEXT_VT));
	if (!sys)
		return FALSE;
	h264->numSystemData = 1;
	h264->pSystemData = sys;
	WLog_Print(h264->log, WLOG_INFO, "H.264 decoding with VideoToolbox");
	return TRUE;
}

const H264_CONTEXT_SUBSYSTEM g_Subsystem_VideoToolbox = { "VideoToolbox", vt_init, vt_uninit,
	                                                      vt_decompress, vt_compress };
