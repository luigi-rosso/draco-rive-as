// Writes what .drc files hold as Google's decoder reads them. Both ends are a
// size and that many bytes, and a result of 0 bytes is a file that it refuses.
// verify/driver.mjs reads the layout.
#include "draco/compression/decode.h"
#include "draco/core/decoder_buffer.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <unistd.h>
#include <vector>

static void put(FILE *f, uint32_t v) { fwrite(&v, 4, 1, f); }

static int entries(const draco::Metadata *m) {
  int n = m->num_entries();
  for (const auto &sub : m->sub_metadatas())
    n += entries(sub.second.get());
  return n;
}

static bool dump(const std::vector<char> &data, FILE *f) {
  draco::DecoderBuffer buffer;
  buffer.Init(data.data(), data.size());
  auto type = draco::Decoder::GetEncodedGeometryType(&buffer);
  if (!type.ok())
    return false;
  draco::Decoder decoder;
  std::unique_ptr<draco::PointCloud> cloud;
  const draco::Mesh *mesh = nullptr;
  if (type.value() == draco::TRIANGULAR_MESH) {
    auto status = decoder.DecodeMeshFromBuffer(&buffer);
    if (!status.ok())
      return false;
    std::unique_ptr<draco::Mesh> m = std::move(status).value();
    mesh = m.get();
    cloud = std::move(m);
  } else {
    auto status = decoder.DecodePointCloudFromBuffer(&buffer);
    if (!status.ok())
      return false;
    cloud = std::move(status).value();
  }
  const uint32_t points = cloud->num_points();
  put(f, points);
  put(f, mesh ? mesh->num_faces() : 0);
  put(f, cloud->num_attributes());
  put(f, cloud->GetMetadata() ? entries(cloud->GetMetadata()) : 0);
  if (mesh) {
    for (draco::FaceIndex i(0); i < mesh->num_faces(); ++i)
      for (int c = 0; c < 3; ++c)
        put(f, mesh->face(i)[c].value());
  }
  for (int a = 0; a < cloud->num_attributes(); ++a) {
    const draco::PointAttribute *att = cloud->attribute(a);
    const uint32_t entry =
        draco::DataTypeLength(att->data_type()) * att->num_components();
    put(f, att->unique_id());
    put(f, att->attribute_type());
    put(f, att->data_type());
    put(f, att->num_components());
    put(f, att->normalized() ? 1 : 0);
    put(f, entry * points);
    for (draco::PointIndex p(0); p < points; ++p)
      fwrite(att->GetAddress(att->mapped_index(p)), 1, entry, f);
  }
  return true;
}

int main() {
  uint32_t size = 0;
  while (fread(&size, 4, 1, stdin) == 1) {
    // Some damaged files keep Google's decoder busy for minutes.
    alarm(3);
    std::vector<char> data(size);
    if (fread(data.data(), 1, size, stdin) != size)
      return 1;
    char *out = nullptr;
    size_t bytes = 0;
    FILE *f = open_memstream(&out, &bytes);
    bool ok = dump(data, f);
    fclose(f);
    put(stdout, ok ? bytes : 0);
    if (ok)
      fwrite(out, 1, bytes, stdout);
    fflush(stdout);
    free(out);
  }
  return 0;
}
