import "dart:convert";
import "dart:io";

import "package:crypto/crypto.dart";
import "package:flutter_test/flutter_test.dart";
import "package:melody/core/artwork.dart";
import "package:path/path.dart" as p;

void main() {
  final fixtures = p.join("test", "fixtures", "artwork");
  // Recorded from the previous mutagen-based reader for the same files.
  final expected =
      (jsonDecode(File(p.join(fixtures, "expected.json")).readAsStringSync())
              as Map<String, Object?>)
          .cast<String, String>();

  for (final MapEntry(key: name, value: digest) in expected.entries) {
    test("reads the same cover as mutagen from $name", () async {
      final artwork = await readEmbeddedArtwork(p.join(fixtures, name));
      expect(artwork.isEmpty ? "" : sha256.convert(artwork).toString(), digest);
    });
  }

  test("prefers the front cover over a larger back cover", () {
    // cover.mp3 also carries a larger "back cover" APIC frame.
    final artwork = readEmbeddedArtworkSync(p.join(fixtures, "cover.mp3"));
    expect(sha256.convert(artwork).toString(), expected["cover.mp3"]);
  });

  for (final name in [
    "tagged.mp3",
    "tagged_v23.mp3",
    "tagged.m4a",
    "tagged.flac",
    "tagged.opus",
    "tagged.ogg",
  ]) {
    test("reads the title and artist of $name", () async {
      final tags = await readEmbeddedTags(p.join("test/fixtures/tags", name));
      expect(tags.title, "Tagged Títle ปั้น");
      expect(tags.artist, "Tagged Ártist");
    });
  }

  test("files without tags name nothing", () async {
    expect(readEmbeddedTagsSync(p.join(fixtures, "no_cover.mp3")), noAudioTags);
    expect(readEmbeddedTagsSync("/no/such/file.mp3"), noAudioTags);
    expect(readEmbeddedTagsSync("/no/such/file.wav"), noAudioTags);
  });

  test("damaged and unknown files have no artwork", () async {
    final directory = await Directory.systemTemp.createTemp("melody-artwork");
    addTearDown(() => directory.delete(recursive: true));
    final damaged = File(p.join(directory.path, "damaged.m4a"))
      ..writeAsBytesSync([0, 0, 0, 3, 1, 2]);
    final unknown = File(p.join(directory.path, "song.wav"))
      ..writeAsBytesSync([1, 2, 3]);
    expect(await readEmbeddedArtwork(damaged.path), isEmpty);
    expect(await readEmbeddedArtwork(unknown.path), isEmpty);
  });

  test("an ID3 header claiming more than the file holds is refused", () {
    final directory = Directory.systemTemp.createTempSync("melody-artwork");
    addTearDown(() => directory.delete(recursive: true));
    // Version 2.4 with the largest syncsafe size (256 MB) in a 14-byte file:
    // read as damaged, without allocating for the claimed size.
    final file = File(p.join(directory.path, "huge.mp3"))
      ..writeAsBytesSync([
        ...latin1.encode("ID3"),
        4,
        0,
        0,
        0x7f,
        0x7f,
        0x7f,
        0x7f,
        1,
        2,
        3,
        4,
      ]);
    expect(readEmbeddedArtworkSync(file.path), isEmpty);
    expect(readEmbeddedLyricsSync(file.path), isEmpty);
    expect(readEmbeddedTagsSync(file.path), noAudioTags);
  });
}
