/*
 * SPDX-FileCopyrightText: Copyright (c) 2026, NVIDIA CORPORATION & AFFILIATES.
 * SPDX-License-Identifier: Apache-2.0
 */
#include "utilities/device_view_staging.hpp"

#include <cudf/column/column_device_view.cuh>
#include <cudf/table/table_device_view.cuh>
#include <cudf/table/table_view.hpp>
#include <rmm/mr/cuda_async_memory_resource.hpp>

#include <chrono>
#include <iostream>

__global__ void delay_kernel()
{
  unsigned long long start, current;
  asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(start));
  do {
    asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(current));
  } while (current - start < 40000000);
}

__global__ void check_table(cudf::table_device_view table, int* output)
{
  auto leaf = table.column(0).child(0);
  *output = table.num_columns() == 2 && table.num_rows() == 3 &&
            leaf.element<int>(0) == 17 && leaf.element<int>(2) == 31 &&
            !leaf.is_valid(1) && leaf.is_valid(0) &&
            table.column(1).element<int>(0) == 23;
}

__global__ void check_column(cudf::column_device_view column, int* output)
{
  auto leaf = column.child(0);
  *output = leaf.element<int>(2) == 31 && !leaf.is_valid(1);
}

__global__ void modify_table(cudf::mutable_table_device_view table)
{
  table.column(0).child(0).element<int>(2) = 37;
}

__global__ void modify_column(cudf::mutable_column_device_view column)
{
  column.child(0).element<int>(2) = 31;
}

namespace {
using clock_type = std::chrono::steady_clock;
double elapsed(clock_type::time_point start)
{
  return std::chrono::duration<double, std::milli>(clock_type::now() - start).count();
}

void require_output(cuda::stream_ref stream, int* device, int expected)
{
  int actual{};
  CUDF_CUDA_TRY(cudaMemcpyAsync(&actual, device, sizeof(int), cudaMemcpyDeviceToHost, stream.get()));
  cudf::detail::sync_stream(stream);
  CUDF_EXPECTS(actual == expected, "Device-view result mismatch");
}

void check_forced_reuse(cuda::stream_ref consumer)
{
  constexpr std::size_t size = 64 * 1024 * 1024;
  int8_t* destination{};
  CUDF_CUDA_TRY(cudaMalloc(&destination, 16));
  int8_t* prior{};
  {
    cudf::detail::device_view_staging_buffer<int8_t> buffer{size, consumer, "reuse"};
    prior = buffer.data();
    buffer.data()[0] = 91;
    delay_kernel<<<1, 1, 0, consumer.get()>>>();
    buffer.copy({destination, 16}, buffer.span().first(16));
  }
  bool ready, same;
  auto start = clock_type::now();
  {
    cudf::detail::device_view_staging_buffer<int8_t> buffer{size, consumer, "reuse"};
    same = buffer.data() == prior;
    ready = cudaStreamQuery(consumer.get()) == cudaSuccess;
    buffer.data()[0] = 12;
    cudf::detail::sync_stream(consumer);
  }
  int8_t actual{};
  CUDF_CUDA_TRY(cudaMemcpy(&actual, destination, 1, cudaMemcpyDeviceToHost));
  CUDF_CUDA_TRY(cudaFree(destination));
  CUDF_EXPECTS(same, "Forced reuse did not exercise the same allocation");
  CUDF_EXPECTS(ready && actual == 91, "DEVICE_VIEW_REUSE_GUARD: pending H2D storage reused early");
  std::cout << "{\"case\":\"forced_reuse\",\"wait_ms\":" << elapsed(start)
            << ",\"correct\":true}\n";
}
}  // namespace

int main(int argc, char** argv)
{
  try {
    CUDF_CUDA_TRY(cudaSetDevice(0));
    cuda::stream stream{cuda::device_ref{0}};
    auto consumer = cuda::stream_ref{stream};
    delay_kernel<<<1, 1, 0, consumer.get()>>>();
    cudf::detail::sync_stream(consumer);
    CUDF_EXPECTS(cudf::config_default_pinned_memory_resource({64 * 1024 * 1024}),
                 "Pinned resource was initialized before the test");
    if (argc > 1 && std::string{argv[1]} == "reuse") {
      check_forced_reuse(consumer);
      return 0;
    }

    rmm::mr::cuda_async_memory_resource resource{64 * 1024 * 1024};
    cudf::memory_resources mr{resource, resource};
    int *data{}, *output{};
    cudf::bitmask_type* mask{};
    CUDF_CUDA_TRY(cudaMalloc(&data, 4 * sizeof(int)));
    CUDF_CUDA_TRY(cudaMalloc(&output, sizeof(int)));
    CUDF_CUDA_TRY(cudaMalloc(&mask, sizeof(cudf::bitmask_type)));
    int input[]{17, 23, 31, 43};
    cudf::bitmask_type bits = 0xfffffffd;
    CUDF_CUDA_TRY(cudaMemcpy(data, input, sizeof(input), cudaMemcpyHostToDevice));
    CUDF_CUDA_TRY(cudaMemcpy(mask, &bits, sizeof(bits), cudaMemcpyHostToDevice));
    cudf::column_view leaf{cudf::data_type{cudf::type_id::INT32}, 3, data, mask, 1};
    cudf::column_view nested{cudf::data_type{cudf::type_id::STRUCT}, 3, nullptr, nullptr, 0, 0, {leaf}};
    cudf::column_view sliced{cudf::data_type{cudf::type_id::INT32}, 3, data, nullptr, 0, 1};
    cudf::table_view table{{nested, sliced}};
    cudf::mutable_column_view mutable_leaf{cudf::data_type{cudf::type_id::INT32}, 3, data, mask, 1};
    cudf::mutable_column_view mutable_nested{
      cudf::data_type{cudf::type_id::STRUCT}, 3, nullptr, nullptr, 0, 0, {mutable_leaf}};

    for (int i = 0; i < 24; ++i) {
      auto table_view = cudf::table_device_view::create(table, consumer, mr);
      check_table<<<1, 1, 0, consumer.get()>>>(*table_view, output);
      require_output(consumer, output, 1);
      auto column_view = cudf::column_device_view::create(nested, consumer, mr);
      check_column<<<1, 1, 0, consumer.get()>>>(*column_view, output);
      require_output(consumer, output, 1);
      auto mutable_table = cudf::mutable_table_device_view::create(
        cudf::mutable_table_view{{mutable_nested}}, consumer, mr);
      modify_table<<<1, 1, 0, consumer.get()>>>(*mutable_table);
      require_output(consumer, data + 2, 37);
      auto mutable_column = cudf::mutable_column_device_view::create(mutable_nested, consumer, mr);
      modify_column<<<1, 1, 0, consumer.get()>>>(*mutable_column);
      require_output(consumer, data + 2, 31);
      auto empty = cudf::table_device_view::create(cudf::table_view{}, consumer, mr);
      CUDF_EXPECTS(empty->num_columns() == 0, "Empty device view changed shape");
      cudf::detail::sync_stream(consumer);
    }
    std::cout << "{\"case\":\"nested_null_sliced_mutable_empty\",\"repetitions\":24,\"correct\":true}\n";

    for (int i = 0; i < 5; ++i) {
      delay_kernel<<<1, 1, 0, consumer.get()>>>();
      auto start = clock_type::now();
      auto first = cudf::table_device_view::create(table, consumer, mr);
      auto first_ms = elapsed(start);
      auto pending_first = cudaStreamQuery(consumer.get()) == cudaErrorNotReady;
      auto second_start = clock_type::now();
      auto second = cudf::table_device_view::create(table, consumer, mr);
      auto second_ms = elapsed(second_start);
      auto pending_second = cudaStreamQuery(consumer.get()) == cudaErrorNotReady;
      check_table<<<1, 1, 0, consumer.get()>>>(*first, output);
      require_output(consumer, output, 1);
      check_table<<<1, 1, 0, consumer.get()>>>(*second, output);
      require_output(consumer, output, 1);
      std::cout << "{\"case\":\"consecutive_views\",\"first_ms\":" << first_ms
                << ",\"second_ms\":" << second_ms << ",\"total_ms\":" << elapsed(start)
                << ",\"pending_first\":" << pending_first
                << ",\"pending_second\":" << pending_second << ",\"correct\":true}\n";
    }
    cudf::detail::sync_stream(consumer);
    CUDF_CUDA_TRY(cudaFree(mask));
    CUDF_CUDA_TRY(cudaFree(output));
    CUDF_CUDA_TRY(cudaFree(data));
    return 0;
  } catch (std::exception const& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
