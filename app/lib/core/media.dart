/// Provider identities independent of titles, paths, UI, and storage records.
library;

const youtubeProviderId = "youtube";
const youtubeMusicName = "YouTube Music";
const youtubeMusicHost = "music.youtube.com";
const youtubeName = "YouTube";
const youtubeHost = "www.youtube.com";

/// Where search, playlists, recommendations, and new downloads come from.
/// Both name the same videos, so a track's identity ([MediaIdentity]) does not
/// depend on the source that found it.
enum MusicSource {
  youtubeMusic("youtube_music", youtubeMusicName, youtubeMusicHost),
  youtube("youtube", youtubeName, youtubeHost);

  const MusicSource(this.id, this.label, this.host);

  /// The form stored in settings.
  final String id;
  final String label;
  final String host;

  /// The stored form of a source, or YouTube Music for anything else.
  static MusicSource parse(Object? value) => values.firstWhere(
    (source) => source.id == value,
    orElse: () => youtubeMusic,
  );
}

const youtubeHosts = {
  "youtube.com",
  "www.youtube.com",
  "m.youtube.com",
  youtubeMusicHost,
  "youtube-nocookie.com",
  "www.youtube-nocookie.com",
  "youtu.be",
};

Uri? _parse(String value) => Uri.tryParse(value.trim());

bool _isHttp(Uri? uri) {
  final scheme = uri?.scheme.toLowerCase();
  return scheme == "http" || scheme == "https";
}

bool isHttpUrl(String value) => _isHttp(_parse(value));

/// Whether [value] is an HTTP(S) URL hosted by YouTube.
bool isYoutubeUrl(String value) {
  final uri = _parse(value);
  return _isHttp(uri) && youtubeHosts.contains(uri!.host.toLowerCase());
}

final _playlistId = RegExp(r"^[A-Za-z0-9_-]+$");

/// YouTube video IDs are 11 of these characters; anything else (such as
/// `..` or a slash) is not one, and must never reach a file name.
final _videoId = RegExp(r"^[A-Za-z0-9_-]{1,64}$");

/// Whether [value] can be a YouTube video ID.
bool isYoutubeVideoId(String value) => _videoId.hasMatch(value);

/// The ID of the playlist [value] links to: its `list` parameter
/// (`/playlist?list=`, or a `/watch` link played from a playlist), or a
/// YouTube Music `/browse/VL<id>` page. Null when it names none.
String? youtubePlaylistId(String value) {
  if (!isYoutubeUrl(value)) return null;
  final uri = _parse(value)!;
  final list = uri.queryParametersAll["list"]?.firstWhere(
    (item) => item.isNotEmpty,
    orElse: () => "",
  );
  if (list != null && list.isNotEmpty) {
    return _playlistId.hasMatch(list) ? list : null;
  }
  final parts = uri.pathSegments.where((part) => part.isNotEmpty).toList();
  if (parts.length == 2 &&
      parts[0] == "browse" &&
      parts[1].startsWith("VL") &&
      parts[1].length > 2 &&
      _playlistId.hasMatch(parts[1])) {
    return parts[1].substring(2);
  }
  return null;
}

/// Whether [value] identifies a specific YouTube playlist.
bool isYoutubePlaylistUrl(String value) => youtubePlaylistId(value) != null;

/// The canonical link of the playlist [value] names, or null when it names none.
String? youtubePlaylistUrl(String value) {
  final id = youtubePlaylistId(value);
  if (id == null) return null;
  return Uri.https(youtubeMusicHost, "/playlist", {"list": id}).toString();
}

String _musicWatchUrl(String videoId) =>
    Uri.https(youtubeMusicHost, "/watch", {"v": videoId}).toString();

/// A canonical YouTube Music watch URL for a YouTube video.
String youtubeMusicTrackUrl(String url, [String mediaId = ""]) {
  if (url.isEmpty || !isHttpUrl(url)) {
    final videoId = mediaId.isNotEmpty ? mediaId : url;
    return isYoutubeVideoId(videoId) ? _musicWatchUrl(videoId) : url;
  }
  final uri = _parse(url)!;
  final host = uri.host.toLowerCase();
  if (!youtubeHosts.contains(host)) return url;
  final path = uri.path;
  String videoId;
  if (host == "youtu.be") {
    final trimmed = path.replaceAll(RegExp(r"^/+|/+$"), "");
    videoId = trimmed.isNotEmpty ? trimmed : mediaId;
  } else if (path.replaceAll(RegExp(r"/+$"), "") == "/watch") {
    final values = uri.queryParametersAll["v"];
    videoId = values != null && values.isNotEmpty ? values.first : mediaId;
  } else if (path.startsWith("/shorts/") ||
      path.startsWith("/live/") ||
      path.startsWith("/embed/")) {
    final last = path.replaceAll(RegExp(r"/+$"), "").split("/").last;
    videoId = last.isNotEmpty ? last : mediaId;
  } else {
    return url;
  }
  // A link whose ID is not one stays as it is, for the caller to refuse.
  return isYoutubeVideoId(videoId) ? _musicWatchUrl(videoId) : url;
}

/// A canonical regular YouTube watch URL for a video [mediaId].
String youtubeVideoUrl(String mediaId) =>
    Uri.https(youtubeHost, "/watch", {"v": mediaId}).toString();

/// The form Melody stores a song's link in for [source]: without playlist or
/// tracking parameters, on that source's host. A link that names no video
/// stays as it is.
String youtubeTrackUrl(String url, MusicSource source) {
  if (source == MusicSource.youtubeMusic) return youtubeMusicTrackUrl(url);
  final identity = MediaIdentity.fromUrl(url);
  return identity == null ? url : youtubeVideoUrl(identity.mediaId);
}

/// The link to share for a stored [source]: a regular YouTube link stays one,
/// and everything else takes the YouTube Music form.
String youtubeShareUrl(String source) =>
    _storedVideoUrl.hasMatch(source) ? source : youtubeMusicTrackUrl(source);

/// Remote identity: provider plus stable media ID.
class MediaIdentity {
  const MediaIdentity(this.provider, this.mediaId);

  final String provider;
  final String mediaId;

  String get key => "$provider:$mediaId";

  static MediaIdentity? fromUrl(String source) {
    final uri = _parse(source);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    final parts = uri.path.replaceAll(RegExp(r"^/+|/+$"), "").split("/");
    var mediaId = "";
    if (host == "youtu.be") {
      mediaId = parts.first;
    } else if (youtubeHosts.contains(host)) {
      final values = uri.queryParametersAll["v"];
      mediaId = values != null && values.isNotEmpty ? values.first : "";
      if (mediaId.isEmpty &&
          parts.length == 2 &&
          const {"shorts", "embed", "live"}.contains(parts[0])) {
        mediaId = parts[1];
      }
    }
    // The ID names files (download staging), so only a real video ID counts.
    if (isYoutubeVideoId(mediaId) && _isHttp(uri)) {
      return MediaIdentity(youtubeProviderId, mediaId);
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is MediaIdentity &&
      other.provider == provider &&
      other.mediaId == mediaId;

  @override
  int get hashCode => Object.hash(provider, mediaId);
}

/// The forms Melody stores sources in.
final _storedMusicUrl = RegExp(
  r"^https://(?:music|www)\.youtube\.com/watch\?v=([A-Za-z0-9_-]+)$",
);
final _storedVideoUrl = RegExp(
  r"^https://www\.youtube\.com/watch\?v=[A-Za-z0-9_-]+$",
);

/// The deduplication key for a source: its media identity when known,
/// otherwise a normalized URL without tracking parameters.
String sourceKey(String source) {
  // Opening the library keys every track; most need no URL parsing.
  final stored = _storedMusicUrl.firstMatch(source);
  if (stored != null) return "$youtubeProviderId:${stored[1]}";
  final identity = MediaIdentity.fromUrl(source);
  if (identity != null) return identity.key;
  final trimmed = source.trim();
  if (trimmed.isEmpty) return "";
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return trimmed;
  final query = uri.queryParametersAll;
  final names =
      query.keys
          .where((name) => !name.toLowerCase().startsWith("utm_"))
          .toList()
        ..sort();
  final filtered = [
    for (final name in names)
      for (final value in query[name]!)
        "${Uri.encodeQueryComponent(name)}=${Uri.encodeQueryComponent(value)}",
  ].join("&");
  var authority = uri.hasAuthority ? uri.authority.toLowerCase() : "";
  if (authority.startsWith("www.")) authority = authority.substring(4);
  final path = uri.path.replaceAll(RegExp(r"/+$"), "");
  final scheme = uri.scheme.toLowerCase();
  final buffer = StringBuffer();
  if (scheme.isNotEmpty) buffer.write("$scheme:");
  if (authority.isNotEmpty || scheme.isNotEmpty) buffer.write("//$authority");
  buffer.write(path);
  if (filtered.isNotEmpty) buffer.write("?$filtered");
  return buffer.toString();
}
