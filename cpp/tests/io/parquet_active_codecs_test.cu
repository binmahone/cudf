/*
 * SPDX-FileCopyrightText: Copyright (c) 2026, NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
#include "io/parquet/reader_impl_chunking_utils.cuh"

#include <cudf_test/base_fixture.hpp>
#include <cudf_test/column_wrapper.hpp>
#include <cudf_test/table_utilities.hpp>

#include <cudf/concatenate.hpp>
#include <cudf/copying.hpp>
#include <cudf/io/parquet.hpp>
#include <cudf/table/table.hpp>

#include <algorithm>
#include <array>
#include <memory>
#include <string>
#include <vector>

namespace {
using cudf::io::parquet::Compression;
using cudf::io::parquet::detail::codec_stats;
using cudf::io::parquet::detail::ColumnChunkDesc;
using cudf::io::parquet::detail::select_active_codecs;

auto make_codecs()
{
  return std::array{codec_stats{Compression::BROTLI},
                    codec_stats{Compression::GZIP},
                    codec_stats{Compression::LZ4_RAW},
                    codec_stats{Compression::SNAPPY},
                    codec_stats{Compression::ZSTD}};
}
}  // namespace

TEST(ParquetActiveCodecSelectionTest, EverySubsetAndEmptyInput)
{
  auto const all = make_codecs();
  for (unsigned mask = 0; mask != 32; ++mask) {
    std::vector<ColumnChunkDesc> chunks(1);
    chunks.front().codec = Compression::UNCOMPRESSED;
    std::vector<Compression> expected;
    for (unsigned i = 0; i != all.size(); ++i) {
      if (mask & (1U << i)) {
        expected.push_back(all[i].compression_type);
        ColumnChunkDesc chunk{};
        chunk.codec = all[i].compression_type;
        chunks.push_back(chunk);
        chunks.push_back(chunk);
      }
    }
    std::reverse(chunks.begin(), chunks.end());
    auto codecs = make_codecs();
    auto active =
      select_active_codecs({chunks.data(), chunks.size()}, {codecs.data(), codecs.size()});
    ASSERT_EQ(active.size(), expected.size());
    for (std::size_t i = 0; i != expected.size(); ++i) {
      EXPECT_EQ(active[i].compression_type, expected[i]);
    }
  }
  auto codecs = make_codecs();
  EXPECT_TRUE(select_active_codecs({}, {codecs.data(), codecs.size()}).empty());
}

class ParquetActiveCodecRoundTripTest : public cudf::test::BaseFixture,
                                        public ::testing::WithParamInterface<bool> {};

TEST_P(ParquetActiveCodecRoundTripTest, MixedSourcesWithNullsRowBoundsAndSubpasses)
{
  constexpr cudf::size_type rows = 4096;
  std::vector<int32_t> values(rows);
  std::vector<bool> valid(rows);
  std::vector<std::string> strings(rows);
  for (cudf::size_type i = 0; i != rows; ++i) {
    values[i]  = i % 257;
    valid[i]   = i % 11 != 0;
    strings[i] = "dictionary_" + std::to_string(i % 13);
  }
  cudf::test::fixed_width_column_wrapper<int32_t> numbers(
    values.begin(), values.end(), valid.begin());
  cudf::test::strings_column_wrapper text(strings.begin(), strings.end(), valid.begin());
  cudf::table_view input{{numbers, text}};
  std::array<std::vector<char>, 3> files;
  std::array compression{cudf::io::compression_type::SNAPPY,
                         cudf::io::compression_type::ZSTD,
                         cudf::io::compression_type::NONE};
  std::vector<cudf::host_span<char>> spans;
  for (std::size_t i = 0; i != files.size(); ++i) {
    auto options = cudf::io::parquet_writer_options::builder(cudf::io::sink_info{&files[i]}, input)
                     .compression(compression[i])
                     .write_v2_headers(GetParam())
                     .row_group_size_rows(1024)
                     .max_page_size_rows(128)
                     .build();
    cudf::io::write_parquet(options);
    spans.emplace_back(files[i].data(), files[i].size());
  }
  auto expected_all = cudf::concatenate(std::vector<cudf::table_view>{input, input, input});
  constexpr cudf::size_type skip = 137;
  constexpr cudf::size_type end  = rows * 3 - 114;
  auto expected = cudf::slice(expected_all->view(), std::vector<cudf::size_type>{skip, end})[0];
  auto source =
    cudf::io::source_info{cudf::host_span<cudf::host_span<char>>{spans.data(), spans.size()}};
  auto options =
    cudf::io::parquet_reader_options::builder(source).skip_rows(skip).num_rows(end - skip).build();
  auto result = cudf::io::read_parquet(options);
  CUDF_TEST_EXPECT_TABLES_EQUAL(expected, result.tbl->view());

  cudf::io::chunked_parquet_reader reader(2048, 8192, options);
  std::vector<std::unique_ptr<cudf::table>> chunks;
  std::vector<cudf::table_view> views;
  while (reader.has_next()) {
    chunks.push_back(reader.read_chunk().tbl);
    views.push_back(chunks.back()->view());
  }
  ASSERT_GT(chunks.size(), 1);
  auto combined = cudf::concatenate(views);
  CUDF_TEST_EXPECT_TABLES_EQUAL(expected, combined->view());
}

INSTANTIATE_TEST_SUITE_P(PageVersions, ParquetActiveCodecRoundTripTest, ::testing::Bool());
