/**
 * @file src/platform/macos/vt_direct_encoder.h
 * @brief Declarations for direct zero-lag VideoToolbox encoder on macOS.
 */
#pragma once

// standard includes
#include <cstdint>
#include <memory>
#include <vector>

// local includes
#include "src/platform/common.h"

namespace platf {

  /**
   * @brief Encoded frame payload and metadata produced by vt_direct_encoder_t.
   */
  struct vt_encoded_frame_t {
    std::vector<uint8_t> data;  ///< Annex-B encoded bitstream bytes.
    int64_t frame_index = 0;  ///< Frame index assigned by the encode loop.
    bool idr = false;  ///< True if the encoded frame is an IDR keyframe.
  };

  /**
   * @brief Direct synchronous VideoToolbox hardware encoder bypassing FFmpeg frame queueing.
   */
  class vt_direct_encoder_t {
  public:
    vt_direct_encoder_t();
    ~vt_direct_encoder_t();

    vt_direct_encoder_t(const vt_direct_encoder_t &) = delete;
    vt_direct_encoder_t &operator=(const vt_direct_encoder_t &) = delete;

    /**
     * @brief Initialize a zero-lag VideoToolbox compression session.
     *
     * @param width Target encoded width in pixels.
     * @param height Target encoded height in pixels.
     * @param framerate Target stream framerate.
     * @param bitrate_bps Target average bitrate in bits per second.
     * @param video_format Sunshine videoFormat (0 = H.264, 1 = HEVC).
     * @param bit_depth Bit depth (8 or 10).
     * @param colorspace_enum Integer cast of video::colorspace_e.
     * @param full_range True when full-range video is negotiated.
     * @return True if initialization succeeded; false otherwise.
     */
    bool init(
      int width,
      int height,
      int framerate,
      int64_t bitrate_bps,
      int video_format,
      int bit_depth,
      int colorspace_enum,
      bool full_range
    );

    /**
     * @brief Capture the CVPixelBuffer reference from img without copying pixels.
     *
     * @param img Captured macOS image wrapper.
     * @return 0 on success, -1 on invalid pixel buffer.
     */
    int convert(img_t &img);

    /**
     * @brief Synchronously encode the latest converted CVPixelBuffer with zero frame lag.
     *
     * @param frame_index Monotonic frame index from Sunshine's encode loop.
     * @param force_idr True to force an IDR keyframe.
     * @return Encoded frame struct (empty data on failure).
     */
    vt_encoded_frame_t encode_frame(int64_t frame_index, bool force_idr);

  private:
    struct impl_t;
    std::unique_ptr<impl_t> impl;
  };

}  // namespace platf
