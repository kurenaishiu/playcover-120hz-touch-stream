/**
 * @file src/platform/macos/vt_direct_encoder.cpp
 * @brief Definitions for direct zero-lag VideoToolbox encoder on macOS.
 */

// system includes
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

// standard includes
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>

// local includes
#include "src/logging.h"
#include "src/platform/macos/av_img_t.h"
#include "src/platform/macos/vt_direct_encoder.h"

namespace platf {
  namespace {
    constexpr uint8_t kAnnexBStartCode[4] = {0x00, 0x00, 0x00, 0x01};

    void set_vt_bool(VTCompressionSessionRef session, CFStringRef key, bool value, const char *name) {
      OSStatus st = VTSessionSetProperty(session, key, value ? kCFBooleanTrue : kCFBooleanFalse);
      if (st != noErr && st != kVTPropertyNotSupportedErr) {
        BOOST_LOG(warning) << "vt_direct: failed setting " << name << " (" << st << ")";
      }
    }

    void set_vt_int(VTCompressionSessionRef session, CFStringRef key, int value, const char *name) {
      CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &value);
      if (!num) {
        return;
      }
      OSStatus st = VTSessionSetProperty(session, key, num);
      CFRelease(num);
      if (st != noErr && st != kVTPropertyNotSupportedErr) {
        BOOST_LOG(warning) << "vt_direct: failed setting " << name << " (" << st << ")";
      }
    }

    void set_vt_double(VTCompressionSessionRef session, CFStringRef key, double value, const char *name) {
      CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &value);
      if (!num) {
        return;
      }
      OSStatus st = VTSessionSetProperty(session, key, num);
      CFRelease(num);
      if (st != noErr && st != kVTPropertyNotSupportedErr) {
        BOOST_LOG(warning) << "vt_direct: failed setting " << name << " (" << st << ")";
      }
    }

    void set_vt_cfstr(VTCompressionSessionRef session, CFStringRef key, CFStringRef value, const char *name) {
      if (!value) {
        return;
      }
      OSStatus st = VTSessionSetProperty(session, key, value);
      if (st != noErr && st != kVTPropertyNotSupportedErr) {
        BOOST_LOG(warning) << "vt_direct: failed setting " << name << " (" << st << ")";
      }
    }

    void append_nalu(std::vector<uint8_t> &dst, const uint8_t *data, size_t size) {
      if (!data || size == 0) {
        return;
      }
      dst.insert(dst.end(), std::begin(kAnnexBStartCode), std::end(kAnnexBStartCode));
      dst.insert(dst.end(), data, data + size);
    }

    void append_parameter_sets(
      std::vector<uint8_t> &dst,
      CMFormatDescriptionRef fmt,
      CMVideoCodecType codec_type,
      bool emit_ps,
      int &nal_len_bytes_out
    ) {
      nal_len_bytes_out = 4;
      if (!fmt) {
        return;
      }

      size_t ps_count = 0;
      int nal_len_hdr = 4;
      if (codec_type == kCMVideoCodecType_H264) {
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, &ps_count, &nal_len_hdr) == noErr) {
          if (nal_len_hdr >= 1 && nal_len_hdr <= 4) {
            nal_len_bytes_out = nal_len_hdr;
          }
          if (emit_ps) {
            for (size_t i = 0; i < ps_count; ++i) {
              const uint8_t *ps_ptr = nullptr;
              size_t ps_len = 0;
              if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps_ptr, &ps_len, nullptr, nullptr) == noErr) {
                append_nalu(dst, ps_ptr, ps_len);
              }
            }
          }
        }
      } else if (codec_type == kCMVideoCodecType_HEVC) {
        if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, &ps_count, &nal_len_hdr) == noErr) {
          if (nal_len_hdr >= 1 && nal_len_hdr <= 4) {
            nal_len_bytes_out = nal_len_hdr;
          }
          if (emit_ps) {
            for (size_t i = 0; i < ps_count; ++i) {
              const uint8_t *ps_ptr = nullptr;
              size_t ps_len = 0;
              if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps_ptr, &ps_len, nullptr, nullptr) == noErr) {
                append_nalu(dst, ps_ptr, ps_len);
              }
            }
          }
        }
      }
    }
  }  // namespace

  struct vt_direct_encoder_t::impl_t {
    VTCompressionSessionRef session = nullptr;
    CVPixelBufferRef current_pb = nullptr;
    CMVideoCodecType codec_type = kCMVideoCodecType_H264;
    int fps = 60;

    std::mutex mtx;
    std::condition_variable cv;
    uint64_t submitted_seq = 0;
    uint64_t expected_seq = 0;
    bool result_ready = false;
    OSStatus result_status = noErr;
    bool result_idr = false;
    std::vector<uint8_t> result_data;
    std::vector<uint8_t> block_scratch;

    uint64_t stats_frames = 0;
    uint64_t stats_idrs = 0;
    double stats_total_ms = 0.0;
    double stats_max_ms = 0.0;
    double stats_max_gap_ms = 0.0;
    std::chrono::steady_clock::time_point stats_window_start {};
    std::chrono::steady_clock::time_point stats_last_done {};

    ~impl_t() {
      if (session) {
        VTCompressionSessionInvalidate(session);
        CFRelease(session);
        session = nullptr;
      }
      if (current_pb) {
        CVPixelBufferRelease(current_pb);
        current_pb = nullptr;
      }
    }

    static void output_callback(
      void *outputCallbackRefCon,
      void *sourceFrameRefCon,
      OSStatus status,
      VTEncodeInfoFlags infoFlags,
      CMSampleBufferRef sampleBuffer
    ) {
      (void) infoFlags;
      auto *self = static_cast<impl_t *>(outputCallbackRefCon);
      const uint64_t seq = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(sourceFrameRefCon));

      std::lock_guard<std::mutex> lock(self->mtx);
      if (seq != self->expected_seq) {
        return;
      }

      self->result_status = status;
      self->result_idr = false;
      self->result_data.clear();

      if (status == noErr && sampleBuffer != nullptr) {
        bool is_idr = true;
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        if (attachments && CFArrayGetCount(attachments) > 0) {
          auto dict = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
          if (dict) {
            auto not_sync = static_cast<CFBooleanRef>(CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync));
            if (not_sync != nullptr && CFBooleanGetValue(not_sync)) {
              is_idr = false;
            }
          }
        }
        self->result_idr = is_idr;

        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
        const size_t total_len = block ? CMBlockBufferGetDataLength(block) : 0;
        self->result_data.reserve(total_len + 256);

        int nal_len_bytes = 4;
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
        append_parameter_sets(self->result_data, fmt, self->codec_type, is_idr || seq == 1, nal_len_bytes);

        if (block && total_len > 0) {
          self->block_scratch.resize(total_len);
          OSStatus copy_st = CMBlockBufferCopyDataBytes(block, 0, total_len, self->block_scratch.data());
          if (copy_st == kCMBlockBufferNoErr) {
            size_t offset = 0;
            while (offset + static_cast<size_t>(nal_len_bytes) <= total_len) {
              uint32_t nalu_len = 0;
              for (int i = 0; i < nal_len_bytes; ++i) {
                nalu_len = (nalu_len << 8) | self->block_scratch[offset + static_cast<size_t>(i)];
              }
              offset += static_cast<size_t>(nal_len_bytes);
              if (nalu_len == 0 || offset + nalu_len > total_len) {
                break;
              }
              append_nalu(self->result_data, self->block_scratch.data() + offset, nalu_len);
              offset += nalu_len;
            }
          } else {
            self->result_status = copy_st;
            self->result_data.clear();
          }
        }
      }

      self->result_ready = true;
      self->cv.notify_one();
    }

    void record_stats(double enc_ms, bool is_idr) {
      auto now = std::chrono::steady_clock::now();
      if (stats_window_start == std::chrono::steady_clock::time_point {}) {
        stats_window_start = now;
      }
      if (stats_last_done != std::chrono::steady_clock::time_point {}) {
        double gap_ms = std::chrono::duration<double, std::milli>(now - stats_last_done).count();
        if (gap_ms > stats_max_gap_ms) {
          stats_max_gap_ms = gap_ms;
        }
      }
      stats_last_done = now;
      stats_frames++;
      if (is_idr) {
        stats_idrs++;
      }
      stats_total_ms += enc_ms;
      if (enc_ms > stats_max_ms) {
        stats_max_ms = enc_ms;
      }

      double elapsed_s = std::chrono::duration<double>(now - stats_window_start).count();
      if (elapsed_s >= 5.0) {
        double out_fps = static_cast<double>(stats_frames) / elapsed_s;
        double avg_enc = stats_frames > 0 ? (stats_total_ms / static_cast<double>(stats_frames)) : 0.0;
        char buf[256];
        std::snprintf(
          buf,
          sizeof(buf),
          "[VT-DIRECT] Encode stats: %.1f fps (avg enc %.2f ms, max enc %.2f ms, max gap %.2f ms, idr=%llu, lag=0)\n",
          out_fps,
          avg_enc,
          stats_max_ms,
          stats_max_gap_ms,
          static_cast<unsigned long long>(stats_idrs)
        );
        const char *log_path = std::getenv("SUNSHINE_STATS_LOG");
        if (log_path && log_path[0] != '\0') {
          std::fputs(buf, stderr);
          if (FILE *fp = std::fopen(log_path, "a")) {
            std::fputs(buf, fp);
            std::fclose(fp);
          }
        }
        stats_frames = 0;
        stats_idrs = 0;
        stats_total_ms = 0.0;
        stats_max_ms = 0.0;
        stats_max_gap_ms = 0.0;
        stats_window_start = now;
      }
    }
  };

  vt_direct_encoder_t::vt_direct_encoder_t():
      impl(std::make_unique<impl_t>()) {
  }

  vt_direct_encoder_t::~vt_direct_encoder_t() = default;

  bool vt_direct_encoder_t::init(
    int width,
    int height,
    int framerate,
    int64_t bitrate_bps,
    int video_format,
    int bit_depth,
    int colorspace_enum,
    bool full_range
  ) {
    (void) full_range;

    if (video_format != 0 && video_format != 1) {
      return false;
    }
    if (video_format == 0 && bit_depth != 8) {
      return false;
    }

    impl->codec_type = (video_format == 0) ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC;
    impl->fps = std::max(framerate, 1);

    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
      kCFAllocatorDefault,
      1,
      &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks
    );
    if (!spec) {
      return false;
    }
    CFDictionarySetValue(spec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue);

    VTCompressionSessionRef session = nullptr;
    OSStatus st = VTCompressionSessionCreate(
      kCFAllocatorDefault,
      width,
      height,
      impl->codec_type,
      spec,
      nullptr,
      kCFAllocatorDefault,
      &impl_t::output_callback,
      impl.get(),
      &session
    );
    CFRelease(spec);

    if (st != noErr || !session) {
      BOOST_LOG(warning) << "vt_direct: VTCompressionSessionCreate failed (" << st << "), falling back";
      return false;
    }

    impl->session = session;

    set_vt_bool(session, kVTCompressionPropertyKey_RealTime, true, "RealTime");
    set_vt_bool(session, kVTCompressionPropertyKey_AllowFrameReordering, false, "AllowFrameReordering");

    int clamped_br = static_cast<int>(std::clamp<int64_t>(bitrate_bps, 500000, 200000000));
    set_vt_int(session, kVTCompressionPropertyKey_AverageBitRate, clamped_br, "AverageBitRate");
    set_vt_int(session, kVTCompressionPropertyKey_ExpectedFrameRate, impl->fps, "ExpectedFrameRate");
    set_vt_int(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, 1000000, "MaxKeyFrameInterval");
    set_vt_double(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 100000.0, "MaxKeyFrameIntervalDuration");

    if (video_format == 0) {
      set_vt_cfstr(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel, "ProfileLevel");
    } else {
      CFStringRef hevc_prof = (bit_depth == 10) ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel;
      set_vt_cfstr(session, kVTCompressionPropertyKey_ProfileLevel, hevc_prof, "ProfileLevel");
    }

    // Apply colorimetry matching video::colorspace_e (0=rec601, 1=rec709, 2=bt2020sdr, 3=bt2020)
    switch (colorspace_enum) {
      case 0:
        set_vt_cfstr(session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_SMPTE_C, "ColorPrimaries");
        set_vt_cfstr(session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, "TransferFunction");
        set_vt_cfstr(session, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4, "YCbCrMatrix");
        break;
      case 2:
        set_vt_cfstr(session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020, "ColorPrimaries");
        set_vt_cfstr(session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_2020, "TransferFunction");
        set_vt_cfstr(session, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020, "YCbCrMatrix");
        break;
      case 3:
        set_vt_cfstr(session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020, "ColorPrimaries");
        set_vt_cfstr(session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, "TransferFunction");
        set_vt_cfstr(session, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020, "YCbCrMatrix");
        break;
      case 1:
      default:
        set_vt_cfstr(session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, "ColorPrimaries");
        set_vt_cfstr(session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, "TransferFunction");
        set_vt_cfstr(session, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, "YCbCrMatrix");
        break;
    }

    st = VTCompressionSessionPrepareToEncodeFrames(session);
    if (st != noErr) {
      BOOST_LOG(warning) << "vt_direct: VTCompressionSessionPrepareToEncodeFrames failed (" << st << "), falling back";
      VTCompressionSessionInvalidate(session);
      CFRelease(session);
      impl->session = nullptr;
      return false;
    }

    BOOST_LOG(info) << "Initialized direct zero-lag VideoToolbox encoder ("
                    << (video_format == 0 ? "H.264" : "HEVC") << " "
                    << width << "x" << height << " @ " << impl->fps << "fps, "
                    << clamped_br << " bps)";
    return true;
  }

  int vt_direct_encoder_t::convert(img_t &img) {
    auto *av_img = static_cast<av_img_t *>(&img);
    if (!av_img->pixel_buffer || !av_img->pixel_buffer->buf) {
      return -1;
    }

    CVPixelBufferRef pb = CVPixelBufferRetain(av_img->pixel_buffer->buf);
    CVBufferRemoveAttachment(pb, kCVImageBufferCGColorSpaceKey);
    if (impl->current_pb) {
      CVPixelBufferRelease(impl->current_pb);
    }
    impl->current_pb = pb;

    // Release capture pool references promptly so SCStream IOSurfaces return immediately
    av_img->pixel_buffer.reset();
    av_img->sample_buffer.reset();
    av_img->data = nullptr;
    return 0;
  }

  vt_encoded_frame_t vt_direct_encoder_t::encode_frame(int64_t frame_index, bool force_idr) {
    vt_encoded_frame_t empty_out;
    if (!impl || !impl->session || !impl->current_pb) {
      return empty_out;
    }

    const auto enc_start = std::chrono::steady_clock::now();

    CFDictionaryRef frame_props = nullptr;
    if (force_idr) {
      const void *keys[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
      const void *vals[] = {kCFBooleanTrue};
      frame_props = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }

    uint64_t seq = 0;
    {
      std::lock_guard<std::mutex> lock(impl->mtx);
      seq = ++impl->submitted_seq;
      impl->expected_seq = seq;
      impl->result_ready = false;
      impl->result_status = noErr;
      impl->result_idr = false;
      impl->result_data.clear();
    }

    const CMTime pts = CMTimeMake(frame_index, impl->fps);
    OSStatus st = VTCompressionSessionEncodeFrame(
      impl->session,
      impl->current_pb,
      pts,
      kCMTimeInvalid,
      frame_props,
      reinterpret_cast<void *>(static_cast<uintptr_t>(seq)),
      nullptr
    );
    if (frame_props) {
      CFRelease(frame_props);
    }

    if (st != noErr) {
      BOOST_LOG(error) << "vt_direct: VTCompressionSessionEncodeFrame failed (" << st << ")";
      return empty_out;
    }

    bool ready = false;
    {
      std::unique_lock<std::mutex> lock(impl->mtx);
      ready = impl->cv.wait_for(lock, std::chrono::milliseconds(200), [&] {
        return impl->result_ready;
      });
    }

    if (!ready) {
      VTCompressionSessionCompleteFrames(impl->session, pts);
      std::unique_lock<std::mutex> lock(impl->mtx);
      ready = impl->cv.wait_for(lock, std::chrono::milliseconds(100), [&] {
        return impl->result_ready;
      });
    }

    vt_encoded_frame_t out;
    bool ok = false;
    {
      std::lock_guard<std::mutex> lock(impl->mtx);
      if (ready && impl->result_status == noErr && !impl->result_data.empty()) {
        out.data = std::move(impl->result_data);
        out.frame_index = frame_index;
        out.idr = impl->result_idr;
        ok = true;
      } else {
        BOOST_LOG(error) << "vt_direct: frame encode incomplete ready=" << ready << " status=" << impl->result_status;
      }
      impl->expected_seq = 0;
    }

    if (!ok) {
      return empty_out;
    }

    const double enc_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - enc_start).count();
    impl->record_stats(enc_ms, out.idr);
    return out;
  }

}  // namespace platf
