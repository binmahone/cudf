/*
 * SPDX-FileCopyrightText: Copyright (c) 2026, NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
#include "io/parquet/reader_impl_chunking_utils.cuh"

#include <array>
#include <chrono>
#include <iostream>
#include <stdexcept>
#include <vector>

using namespace cudf::io::parquet::detail;
using cudf::host_span;
using cudf::io::parquet::Compression;

static auto codecs()
{
  return std::array{codec_stats{Compression::BROTLI},
                    codec_stats{Compression::GZIP},
                    codec_stats{Compression::LZ4_RAW},
                    codec_stats{Compression::SNAPPY},
                    codec_stats{Compression::ZSTD}};
}

static void require(bool condition, char const* message)
{
  if (!condition) throw std::runtime_error(message);
}

static void test_selection()
{
  auto const types = codecs();
  for (unsigned mask = 0; mask != 32; ++mask) {
    std::vector<ColumnChunkDesc> chunks(1);
    chunks[0].codec = Compression::UNCOMPRESSED;
    std::vector<Compression> expected;
    for (unsigned i = 0; i != 5; ++i) {
      if (mask & (1U << i)) {
        expected.push_back(types[i].compression_type);
        ColumnChunkDesc chunk{};
        chunk.codec = types[i].compression_type;
        chunks.push_back(chunk);
        chunks.push_back(chunk);
      }
    }
    std::reverse(chunks.begin(), chunks.end());
    auto stats = codecs();
    auto active =
      select_active_codecs({chunks.data(), chunks.size()}, {stats.data(), stats.size()});
    require(active.size() == expected.size(), "active codec count");
    for (std::size_t i = 0; i != expected.size(); ++i)
      require(active[i].compression_type == expected[i], "codec order or membership");
  }
  auto stats = codecs();
  require(select_active_codecs({}, {stats.data(), stats.size()}).empty(), "empty chunks");
}

static auto collect(std::vector<ColumnChunkDesc> const& chunks,
                    std::vector<PageInfo>& pages,
                    host_span<bool const> mask,
                    bool candidate)
{
  auto stats = codecs();
  host_span<codec_stats> active{stats.data(), stats.size()};
  if (candidate) active = select_active_codecs({chunks.data(), chunks.size()}, active);
  for (auto& stat : active) {
    stat.add_pages({chunks.data(), chunks.size()},
                   {pages.data(), pages.size()},
                   codec_stats::page_selection::DICT_PAGES,
                   {});
    stat.add_pages({chunks.data(), chunks.size()},
                   {pages.data(), pages.size()},
                   codec_stats::page_selection::NON_DICT_PAGES,
                   mask);
  }
  std::array<std::array<std::size_t, 5>, 5> result{};
  auto const types = codecs();
  for (auto const& stat : active) {
    auto idx = std::find_if(
                 types.begin(),
                 types.end(),
                 [&](auto const& type) { return type.compression_type == stat.compression_type; }) -
               types.begin();
    result[idx] = {stat.num_pages,
                   stat.num_level_pages,
                   static_cast<std::size_t>(stat.max_decompressed_size),
                   stat.total_decomp_size,
                   stat.total_output_size};
  }
  return result;
}

static void test_statistics()
{
  std::array<std::uint8_t, 128> bytes{};
  auto const types = codecs();
  for (unsigned codec_mask = 0; codec_mask != 32; ++codec_mask) {
    std::vector<ColumnChunkDesc> chunks(6);
    for (unsigned i = 0; i != 5; ++i)
      chunks[i].codec =
        codec_mask & (1U << i) ? types[i].compression_type : Compression::UNCOMPRESSED;
    chunks[5].codec = Compression::UNCOMPRESSED;
    std::vector<PageInfo> pages(48);
    std::array<bool, 48> mask{};
    for (unsigned i = 0; i != pages.size(); ++i) {
      auto& page                  = pages[i];
      page.chunk_idx              = i % 6;
      page.page_data              = bytes.data();
      page.compressed_page_size   = 64;
      page.uncompressed_page_size = 96;
      page.flags = i / 6 == 0 ? PAGEINFO_FLAGS_DICTIONARY : (i / 6 < 3 ? 0 : PAGEINFO_FLAGS_V2);
      page.is_compressed                     = i / 6 != 4;
      page.lvl_bytes[level_type::DEFINITION] = i / 6 >= 3 ? 8 : 0;
      page.lvl_bytes[level_type::REPETITION] = 0;
      if (i / 6 == 5) page.compressed_page_size = 8;
      if (i / 6 == 6) page.uncompressed_page_size = 8;
      mask[i] = i / 6 != 2;
    }
    for (bool masked : {false, true}) {
      host_span<bool const> selected =
        masked ? host_span<bool const>{mask.data(), mask.size()} : host_span<bool const>{};
      require(collect(chunks, pages, selected, false) == collect(chunks, pages, selected, true),
              "dictionary, V1/V2, level-only, masked statistics mismatch");
    }
  }
}

int main()
{
  test_selection();
  test_statistics();
  std::cout << "{\"tests\":\"32 codec sets, stable order, duplicates, empty chunks, mixed page "
               "statistics passed\"}"
            << std::endl;
  std::array<std::uint8_t, 128> bytes{};
  std::size_t volatile sink = 0;
  for (std::size_t count : {128, 1024, 8192, 65536}) {
    std::vector<ColumnChunkDesc> chunks(16);
    for (auto& chunk : chunks)
      chunk.codec = Compression::SNAPPY;
    std::vector<PageInfo> pages(count);
    for (std::size_t i = 0; i != count; ++i) {
      pages[i].chunk_idx              = i % chunks.size();
      pages[i].page_data              = bytes.data();
      pages[i].compressed_page_size   = 64;
      pages[i].uncompressed_page_size = 96;
      pages[i].flags                  = i % 64 == 0 ? PAGEINFO_FLAGS_DICTIONARY : 0;
    }
    auto const repeats = std::max<std::size_t>(20, 1000000 / count);
    for (unsigned round = 0; round != 6; ++round) {
      for (unsigned order = 0; order != 2; ++order) {
        bool const candidate = (order + round) % 2;
        auto start           = std::chrono::steady_clock::now();
        for (std::size_t i = 0; i != repeats; ++i) {
          auto value = collect(chunks, pages, {}, candidate);
          sink       = value[3][4];
        }
        auto seconds =
          std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
        std::cout << "{\"pages\":" << count << ",\"candidate\":" << candidate
                  << ",\"round\":" << round << ",\"repeats\":" << repeats
                  << ",\"seconds_per_call\":" << seconds / repeats << "}" << std::endl;
      }
    }
  }
  return sink == 0;
}
