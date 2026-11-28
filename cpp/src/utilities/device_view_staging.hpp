/*
 * SPDX-FileCopyrightText: Copyright (c) 2026, NVIDIA CORPORATION & AFFILIATES.
 * SPDX-License-Identifier: Apache-2.0
 */
#pragma once

#include <cudf/detail/utilities/cuda.hpp>
#include <cudf/detail/utilities/cuda_memcpy.hpp>
#include <cudf/detail/utilities/host_vector.hpp>
#include <cudf/utilities/pinned_memory.hpp>

#include <cuda/stream>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <type_traits>
#include <unordered_map>

namespace cudf::detail {
inline bool isolated_device_view_staging()
{
  static bool const enabled = [] {
    auto const value = std::getenv("LIBCUDF_DEVICE_VIEW_STAGING");
    CUDF_EXPECTS(value == nullptr || std::strcmp(value, "control") == 0 ||
                   std::strcmp(value, "isolated") == 0,
                 "Unknown experimental device-view staging mode");
    return value != nullptr && std::strcmp(value, "isolated") == 0;
  }();
  return enabled;
}

inline cuda::stream_ref device_view_allocation_stream()
{
  int device{};
  CUDF_CUDA_TRY(cudaGetDevice(&device));
  thread_local std::unordered_map<int, cuda::stream> streams;
  return streams.try_emplace(device, cuda::device_ref{device}).first->second;
}

/** CPU-ready staging whose deallocation follows its consumer stream. */
template <typename T>
class device_view_staging_buffer {
  static_assert(std::is_same_v<T, char> || std::is_same_v<T, int8_t>);

 public:
  device_view_staging_buffer(std::size_t size, cuda::stream_ref stream, char const* kind)
    : resource_{cudf::get_pinned_memory_resource()},
      consumer_{stream},
      size_{size},
      kind_{kind},
      isolated_{isolated_device_view_staging()}
  {
    if (!isolated_) {
      control_.emplace(size, rmm_host_allocator<T>{resource_, consumer_});
      data_ = control_->data();
    } else if (size != 0) {
      auto const allocation = device_view_allocation_stream();
      data_ = static_cast<T*>(resource_.allocate(allocation, size, alignof(T)));
      try {
        // Reused storage must be ready before the CPU constructs metadata in it.
        cudf::detail::sync_stream(allocation);
        std::memset(data_, 0, size_);
      } catch (...) {
        resource_.deallocate(allocation, data_, size_, alignof(T));
        throw;
      }
    }
  }

  ~device_view_staging_buffer()
  {
    if (isolated_ && data_ != nullptr) {
      // The resource cannot recycle this storage before the queued H2D copy completes.
      resource_.deallocate(consumer_, data_, size_, alignof(T));
    }
  }
  device_view_staging_buffer(device_view_staging_buffer const&)            = delete;
  device_view_staging_buffer& operator=(device_view_staging_buffer const&) = delete;

  T* data() const { return data_; }
  host_span<T const> span() const { return {data_, size_, true}; }

  void copy(device_span<T> destination, host_span<T const> source)
  {
    if (isolated_) {
      cudf::detail::cuda_memcpy_async(destination, source, consumer_);
    } else {
      cudf::detail::cuda_memcpy(destination, source, consumer_);
    }
    static std::atomic<bool> reported{false};
    if (!reported.load(std::memory_order_relaxed) &&
        !reported.exchange(true, std::memory_order_relaxed)) {
      std::fprintf(stderr,
                   "DEVICE_VIEW_STAGING_EXECUTED mode=%s kind=%s bytes=%zu\n",
                   isolated_ ? "isolated" : "control",
                   kind_,
                   size_);
    }
  }

 private:
  rmm::host_device_async_resource_ref resource_;
  cuda::stream_ref consumer_;
  std::size_t size_;
  char const* kind_;
  bool isolated_;
  T* data_{};
  std::optional<host_vector<T>> control_;
};
}  // namespace cudf::detail
