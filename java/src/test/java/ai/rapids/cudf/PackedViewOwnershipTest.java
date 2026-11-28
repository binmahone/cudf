/*
 * SPDX-FileCopyrightText: Copyright (c) 2026, NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package ai.rapids.cudf;

import org.junit.jupiter.api.Test;

import static ai.rapids.cudf.AssertUtils.assertTablesAreEqual;
import static org.junit.jupiter.api.Assertions.assertEquals;

class PackedViewOwnershipTest extends CudfTestBase {
  @Test
  void unpackedStringsRetainAllocationAfterPackedOwnerCloses() {
    try (Table expected = new Table.TestBuilder()
        .column("abc", null, "", "longer string")
        .column(1, 2, null, 4)
        .build()) {
      DeviceMemoryBuffer allocation;
      Table restored = null;
      try {
        try (ContiguousTable packed = expected.contiguousSplit()[0]) {
          allocation = packed.getBuffer();
          assertEquals(1, allocation.getRefCount());
          restored = Table.fromPackedTable(packed.getMetadataDirectBuffer(), allocation);
          assertEquals(3, allocation.getRefCount());
        }
        assertEquals(2, allocation.getRefCount());
        assertTablesAreEqual(expected, restored);
        try (BaseDeviceMemoryBuffer data = restored.getColumn(0).getDeviceBufferFor(BufferType.DATA)) {
          assertEquals(16, data.getLength());
        }
      } finally {
        if (restored != null) {
          restored.close();
        }
      }
      assertEquals(0, allocation.getRefCount());
    }
  }
}
