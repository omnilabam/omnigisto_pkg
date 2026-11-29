import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:omnigisto_pkg/src/dicom/dicom.dart';
import 'package:omnigisto_pkg/src/dicom/dicom_slide.dart';
import 'package:omnigisto_pkg/src/jpeg2000/jpeg2000.dart';
import 'package:omnigisto_pkg/types/types.dart';

import 'leica_scn.dart';

/// Adapter for Leica SCN BigTIFF/TIFF whole slide images.
///
/// Implements DICOM-like multi-channel fluorescence capabilities:
/// - Parsing of `<scn>` XML collection
/// - Macro separation into `associations['macro']` (excluded from `levels`)
/// - Grouping tissue images by view into a single pyramidal series
/// - Fluorescence channels with names, colors, and wavelengths
/// - Single-channel selection, multi-channel composite blending, and window/level
class LeicaSlideFile extends SvsFile {
  final LeicaScnCollection collection;
  final List<LeicaSlideLevel> levels = [];
  final Map<String, LeicaAssociatedRaster> associations = {};
  final List<DicomChannelInfo> channels;
  final Map<String, String> properties;

  int _activeChannel = 0;
  int? _activeChannelColor;
  double? _windowCenter;
  double? _windowWidth;
  bool _autoWindowLevel = false;
  List<DicomChannelBlend>? _compositeChannels;

  LeicaSlideFile(
    RandomAccessFile raf,
    Endian endian,
    int firstIfdOffset,
    bool isBigTiff,
    String? path,
    int maxConcurrency, {
    required this.collection,
    required this.channels,
    required this.properties,
  }) : super(raf, endian, firstIfdOffset, isBigTiff, path, maxConcurrency);

  int get channelCount => channels.length;

  int get activeChannel => _activeChannel;

  int? get activeChannelColor => _activeChannelColor;

  double? get windowCenter => _windowCenter;

  double? get windowWidth => _windowWidth;

  bool get autoWindowLevel => _autoWindowLevel;

  List<DicomChannelBlend>? get compositeChannels => _compositeChannels;

  void ensureOpen() {
    if (isClosed) throw StateError('Cannot read from a closed SvsFile');
  }

  DicomChannelInfo? findChannel(Object channelIndexOrName) {
    if (channelIndexOrName is int) {
      if (channelIndexOrName >= 0 && channelIndexOrName < channels.length) {
        return channels[channelIndexOrName];
      }
      return null;
    }
    final needle = channelIndexOrName.toString().trim().toLowerCase();
    for (final ch in channels) {
      if (ch.name.toLowerCase() == needle ||
          ch.id.toLowerCase() == needle ||
          ch.description?.toLowerCase() == needle) {
        return ch;
      }
    }
    final asInt = int.tryParse(needle);
    if (asInt != null && asInt >= 0 && asInt < channels.length) {
      return channels[asInt];
    }
    return null;
  }

  bool selectChannel(
    Object channelIndexOrName, {
    int? displayColor,
    double? windowCenter,
    double? windowWidth,
    int? slice,
  }) {
    final ch = findChannel(channelIndexOrName);
    if (ch == null) return false;
    _activeChannel = ch.index;
    _activeChannelColor = displayColor ?? ch.displayColor;
    _windowCenter = windowCenter ?? ch.windowCenter;
    _windowWidth = windowWidth ?? ch.windowWidth;
    _compositeChannels = null;
    return true;
  }

  void setCompositeChannels(
    List<DicomChannelBlend>? composite, {
    int? slice,
  }) {
    if (composite == null || composite.isEmpty) {
      _compositeChannels = null;
      return;
    }
    _compositeChannels = List.unmodifiable(composite);
  }

  List<DicomChannelBlend> configureDapiComposite({
    List<DicomChannelBlend>? defaultChannels,
  }) {
    if (defaultChannels != null && defaultChannels.isNotEmpty) {
      setCompositeChannels(defaultChannels);
      return defaultChannels;
    }

    final blends = <DicomChannelBlend>[];
    for (final ch in channels) {
      final color = ch.displayColor ??
          inferChannelColor(ch.name, ch.illuminationWaveLength, ch.index);
      blends.add(DicomChannelBlend(
        channelIndex: ch.index,
        channelName: ch.name,
        color: color,
        weight: 1.0,
        windowCenter: ch.windowCenter,
        windowWidth: ch.windowWidth,
      ));
    }
    setCompositeChannels(blends);
    return blends;
  }

  void setWindowLevel({
    double? center,
    double? width,
    bool? auto,
  }) {
    if (center != null) _windowCenter = center;
    if (width != null) _windowWidth = width;
    if (auto != null) _autoWindowLevel = auto;
  }

  SvsFullMetadata fullMetadata() {
    ensureOpen();
    final double baseWidth = levels.isNotEmpty ? levels.first.width.toDouble() : 1.0;
    return SvsFullMetadata(
      levels: [
        for (final level in levels)
          level.info(
            'level',
            downsample: (baseWidth > 0 && level.width > 0)
                ? (baseWidth / level.width)
                : 1.0,
            properties: properties,
          ),
      ],
      associations: {
        for (final entry in associations.entries)
          entry.key: entry.value.info(entry.key),
      },
    );
  }

  SvsMetadata metadata() {
    ensureOpen();
    final level = levels.isNotEmpty ? levels.first : null;
    final ch = (_activeChannel >= 0 && _activeChannel < channels.length)
        ? channels[_activeChannel]
        : null;
    return SvsMetadata(
      width: level?.width ?? 0,
      height: level?.height ?? 0,
      tileWidth: level?.tileWidth,
      tileHeight: level?.tileHeight,
      compression: level?.compressionName,
      properties: Map.of(properties),
      displayColor: _activeChannelColor ?? ch?.displayColor,
    );
  }

  LeicaSlideLevel? levelAt(int index) {
    ensureOpen();
    if (index < 0 || index >= levels.length) return null;
    return levels[index];
  }

  Future<Uint8List?> readTile(
    int layerIndex,
    int tileX,
    int tileY, {
    int? channel,
    String? channelName,
    int? slice,
    CancellationToken? cancelToken,
  }) async {
    ensureOpen();
    final level = levelAt(layerIndex);
    if (level == null) return null;

    final chIdx = _resolveChannelIndex(channel: channel, channelName: channelName);
    return level.readTile(
      this,
      tileX,
      tileY,
      channelIndex: chIdx,
      cancelToken: cancelToken,
    );
  }

  Future<img.Image?> readTileImage(
    int layerIndex,
    int tileX,
    int tileY, {
    bool applyColorScheme = true,
    bool applyDisplayColor = true,
    int? displayColor,
    int? channel,
    String? channelName,
    int? slice,
    List<DicomChannelBlend>? compositeChannels,
    double? windowCenter,
    double? windowWidth,
    bool? autoWindow,
    CancellationToken? cancelToken,
  }) async {
    ensureOpen();
    final level = levelAt(layerIndex);
    if (level == null) return null;

    final effectiveComposite = (channel == null && channelName == null)
        ? (compositeChannels ?? _compositeChannels)
        : compositeChannels;

    if (effectiveComposite != null && effectiveComposite.isNotEmpty) {
      return level.readCompositeTileImage(
        this,
        tileX,
        tileY,
        effectiveComposite,
        windowCenter: windowCenter ?? _windowCenter,
        windowWidth: windowWidth ?? _windowWidth,
        autoWindow: autoWindow ?? _autoWindowLevel,
        cancelToken: cancelToken,
      );
    }

    final chIdx = _resolveChannelIndex(channel: channel, channelName: channelName);
    final chInfo = (chIdx >= 0 && chIdx < channels.length) ? channels[chIdx] : null;

    final effDisplayColor = displayColor ??
        (applyDisplayColor ? (_activeChannelColor ?? chInfo?.displayColor) : null);

    return level.readTileImage(
      this,
      tileX,
      tileY,
      channelIndex: chIdx,
      applyColorScheme: applyColorScheme,
      displayColor: effDisplayColor,
      windowCenter: windowCenter ?? _windowCenter ?? chInfo?.windowCenter,
      windowWidth: windowWidth ?? _windowWidth ?? chInfo?.windowWidth,
      autoWindow: autoWindow ?? _autoWindowLevel,
      cancelToken: cancelToken,
    );
  }

  Future<img.Image?> readRegion(
    int layerIndex,
    int x,
    int y,
    int width,
    int height, {
    bool applyColorScheme = true,
    bool applyDisplayColor = true,
    int? displayColor,
    int? channel,
    String? channelName,
    int? slice,
    List<DicomChannelBlend>? compositeChannels,
    double? windowCenter,
    double? windowWidth,
    bool? autoWindow,
    CancellationToken? cancelToken,
  }) async {
    ensureOpen();
    final level = levelAt(layerIndex);
    if (level == null || width <= 0 || height <= 0) return null;

    final out = img.Image(width: width, height: height, numChannels: 3);
    out.clear(img.ColorRgb8(0, 0, 0));

    final tW = level.tileWidth;
    final tH = level.tileHeight;
    final startTx = math.max(0, x ~/ tW);
    final endTx = math.min(level.tilesAcross - 1, (x + width - 1) ~/ tW);
    final startTy = math.max(0, y ~/ tH);
    final endTy = math.min(level.tilesDown - 1, (y + height - 1) ~/ tH);

    for (var ty = startTy; ty <= endTy; ty++) {
      for (var tx = startTx; tx <= endTx; tx++) {
        if (cancelToken?.isCancelled == true) return null;
        final tileImg = await readTileImage(
          layerIndex,
          tx,
          ty,
          applyColorScheme: applyColorScheme,
          applyDisplayColor: applyDisplayColor,
          displayColor: displayColor,
          channel: channel,
          channelName: channelName,
          slice: slice,
          compositeChannels: compositeChannels,
          windowCenter: windowCenter,
          windowWidth: windowWidth,
          autoWindow: autoWindow,
          cancelToken: cancelToken,
        );
        if (tileImg == null) continue;

        final tileLeft = tx * tW;
        final tileTop = ty * tH;
        final srcX = math.max(0, x - tileLeft);
        final srcY = math.max(0, y - tileTop);
        final dstX = math.max(0, tileLeft - x);
        final dstY = math.max(0, tileTop - y);
        final copyW = math.min(tileImg.width - srcX, width - dstX);
        final copyH = math.min(tileImg.height - srcY, height - dstY);

        if (copyW > 0 && copyH > 0) {
          img.compositeImage(
            out,
            tileImg,
            srcX: srcX,
            srcY: srcY,
            srcW: copyW,
            srcH: copyH,
            dstX: dstX,
            dstY: dstY,
          );
        }
      }
    }

    return out;
  }

  Future<Uint8List?> readLevelImage(
    int layerIndex, {
    int? channel,
    String? channelName,
    int? slice,
    List<DicomChannelBlend>? compositeChannels,
    double? windowCenter,
    double? windowWidth,
    bool? autoWindow,
    CancellationToken? cancelToken,
  }) async {
    ensureOpen();
    final level = levelAt(layerIndex);
    if (level == null) return null;

    final image = await readRegion(
      layerIndex,
      0,
      0,
      level.width,
      level.height,
      channel: channel,
      channelName: channelName,
      slice: slice,
      compositeChannels: compositeChannels,
      windowCenter: windowCenter,
      windowWidth: windowWidth,
      autoWindow: autoWindow,
      cancelToken: cancelToken,
    );
    if (image == null) return null;
    return Uint8List.fromList(img.encodeJpg(image, quality: 90));
  }

  Future<Uint8List?> readAssociatedImage(
    String type, {
    CancellationToken? cancelToken,
  }) async {
    ensureOpen();
    final assoc = associations[type];
    if (assoc == null) return null;
    return assoc.readImage(this, cancelToken: cancelToken);
  }

  Future<img.Image?> readAssociatedImageDecoded(
    String type, {
    bool applyColorScheme = true,
    bool applyDisplayColor = true,
    int? displayColor,
    CancellationToken? cancelToken,
  }) async {
    ensureOpen();
    final assoc = associations[type];
    if (assoc == null) return null;
    return assoc.readImageDecoded(
      this,
      applyColorScheme: applyColorScheme,
      applyDisplayColor: applyDisplayColor,
      displayColor: displayColor,
      cancelToken: cancelToken,
    );
  }

  int _resolveChannelIndex({int? channel, String? channelName}) {
    if (channel != null) {
      return channel.clamp(0, math.max(0, channels.length - 1));
    }
    if (channelName != null) {
      final ch = findChannel(channelName);
      if (ch != null) return ch.index;
    }
    return _activeChannel.clamp(0, math.max(0, channels.length - 1));
  }
}

/// A resolution level in the Leica slide pyramid.
class LeicaSlideLevel {
  final int levelIndex;
  final int width;
  final int height;
  final int tileWidth;
  final int tileHeight;
  final int tilesAcross;
  final int tilesDown;
  final Map<int, LeicaChannelRaster> channels;

  LeicaSlideLevel({
    required this.levelIndex,
    required this.width,
    required this.height,
    required this.tileWidth,
    required this.tileHeight,
    required this.channels,
  })  : tilesAcross = (width + tileWidth - 1) ~/ tileWidth,
        tilesDown = (height + tileHeight - 1) ~/ tileHeight;

  String get compressionName {
    final raster = channels.values.firstOrNull;
    if (raster == null) return 'Unknown';
    switch (raster.compression) {
      case 7:
        return 'JPEG';
      case 8:
      case 32946:
        return 'Deflate';
      case 5:
        return 'LZW';
      case 1:
        return 'Raw';
      case 33003:
      case 33005:
        return 'JPEG 2000';
      default:
        return 'Compression-${raster.compression}';
    }
  }

  SvsImageInfo info(
    String type, {
    double downsample = 1.0,
    Map<String, String>? properties,
  }) {
    final raster = channels.values.firstOrNull;
    return SvsImageInfo(
      type: type,
      width: width,
      height: height,
      tileWidth: tileWidth,
      tileHeight: tileHeight,
      compression: compressionName,
      downsample: downsample,
      properties: properties ?? const {},
      displayColor: raster?.displayColor,
    );
  }

  bool containsTile(int x, int y) =>
      x >= 0 && x < tilesAcross && y >= 0 && y < tilesDown;

  Future<Uint8List?> readTile(
    SvsFile svs,
    int tileX,
    int tileY, {
    required int channelIndex,
    CancellationToken? cancelToken,
  }) async {
    if (!containsTile(tileX, tileY) || cancelToken?.isCancelled == true) {
      return null;
    }
    final raster = channels[channelIndex] ?? channels.values.firstOrNull;
    if (raster == null) return null;
    return raster.readTile(svs, tileX, tileY, cancelToken: cancelToken);
  }

  Future<img.Image?> readTileImage(
    SvsFile svs,
    int tileX,
    int tileY, {
    required int channelIndex,
    bool applyColorScheme = true,
    int? displayColor,
    double? windowCenter,
    double? windowWidth,
    bool autoWindow = false,
    CancellationToken? cancelToken,
  }) async {
    if (!containsTile(tileX, tileY) || cancelToken?.isCancelled == true) {
      return null;
    }
    final raster = channels[channelIndex] ?? channels.values.firstOrNull;
    if (raster == null) return null;

    final tileBytes = await raster.readTile(svs, tileX, tileY, cancelToken: cancelToken);
    if (tileBytes == null || cancelToken?.isCancelled == true) return null;

    if (tileBytes.isEmpty) {
      final blank = img.Image(width: tileWidth, height: tileHeight, numChannels: 3);
      blank.clear(img.ColorRgb8(0, 0, 0));
      return blank;
    }

    final decoded = _decodeTile(
      rawBytes: tileBytes,
      tileWidth: tileWidth,
      tileHeight: tileHeight,
      compression: raster.compression,
      samplesPerPixel: raster.samplesPerPixel,
      predictor: raster.predictor,
      photometricInterpretation: raster.photometricInterpretation,
      jpegTables: raster.jpegTables,
      colorMap: raster.colorMap,
      applyColorScheme: applyColorScheme,
    );

    if (decoded == null || cancelToken?.isCancelled == true) return null;

    // Apply window/level adjustment if specified
    img.Image adjusted = decoded;
    if (windowCenter != null && windowWidth != null && windowWidth > 0) {
      adjusted = _applyWindowLevel(decoded, windowCenter, windowWidth);
    } else if (autoWindow) {
      adjusted = _applyAutoWindow(decoded);
    }

    // Apply display color tinting
    final effColor = displayColor ?? raster.displayColor;
    if (effColor != null && effColor != 0) {
      adjusted = _applyDisplayColor(adjusted, effColor);
    }

    return adjusted;
  }

  Future<img.Image?> readCompositeTileImage(
    SvsFile svs,
    int tileX,
    int tileY,
    List<DicomChannelBlend> blends, {
    double? windowCenter,
    double? windowWidth,
    bool autoWindow = false,
    CancellationToken? cancelToken,
  }) async {
    if (!containsTile(tileX, tileY) || cancelToken?.isCancelled == true) {
      return null;
    }

    final pixelCount = tileWidth * tileHeight;
    final outRgb = Uint8List(pixelCount * 3);
    var anyDecoded = false;

    for (final blend in blends) {
      if (blend.weight <= 0 || blend.color == 0) continue;
      final chIdx = blend.channelIndex ?? 0;
      final raster = channels[chIdx];
      if (raster == null) continue;

      final tileBytes = await raster.readTile(svs, tileX, tileY, cancelToken: cancelToken);
      if (tileBytes == null || tileBytes.isEmpty) continue;

      final decoded = _decodeTile(
        rawBytes: tileBytes,
        tileWidth: tileWidth,
        tileHeight: tileHeight,
        compression: raster.compression,
        samplesPerPixel: raster.samplesPerPixel,
        predictor: raster.predictor,
        photometricInterpretation: raster.photometricInterpretation,
        jpegTables: raster.jpegTables,
        colorMap: raster.colorMap,
      );
      if (decoded == null) continue;
      anyDecoded = true;

      // Extract 8-bit intensity per pixel
      final intensities = _extractIntensity(
        decoded,
        windowCenter: blend.windowCenter ?? windowCenter ?? raster.channelInfo.windowCenter,
        windowWidth: blend.windowWidth ?? windowWidth ?? raster.channelInfo.windowWidth,
        autoWindow: blend.autoWindow ?? autoWindow,
      );

      final weight = blend.weight;
      final rScale = ((blend.color >> 16) & 0xFF) * weight / 255.0;
      final gScale = ((blend.color >> 8) & 0xFF) * weight / 255.0;
      final bScale = (blend.color & 0xFF) * weight / 255.0;

      final count = math.min(pixelCount, intensities.length);
      for (var i = 0, p = 0; i < count; i++, p += 3) {
        final v = intensities[i];
        if (v == 0) continue;
        final r = outRgb[p] + (v * rScale).round();
        final g = outRgb[p + 1] + (v * gScale).round();
        final b = outRgb[p + 2] + (v * bScale).round();
        outRgb[p] = r > 255 ? 255 : (r < 0 ? 0 : r);
        outRgb[p + 1] = g > 255 ? 255 : (g < 0 ? 0 : g);
        outRgb[p + 2] = b > 255 ? 255 : (b < 0 ? 0 : b);
      }
    }

    if (!anyDecoded) {
      final blank = img.Image(width: tileWidth, height: tileHeight, numChannels: 3);
      blank.clear(img.ColorRgb8(0, 0, 0));
      return blank;
    }

    return img.Image.fromBytes(
      width: tileWidth,
      height: tileHeight,
      bytes: outRgb.buffer,
      numChannels: 3,
      order: img.ChannelOrder.rgb,
    );
  }
}

/// Raster metadata and tile offsets for a single channel at one resolution layer.
class LeicaChannelRaster {
  final int ifdOffset;
  final int width;
  final int height;
  final int tileWidth;
  final int tileHeight;
  final int tilesAcross;
  final int tilesDown;
  final int compression;
  final int samplesPerPixel;
  final int predictor;
  final int photometricInterpretation;
  final List<int> tileOffsets;
  final List<int> tileByteCounts;
  final Uint8List? jpegTables;
  final Uint8List? iccProfile;
  final List<int>? colorMap;
  final int? displayColor;
  final DicomChannelInfo channelInfo;

  LeicaChannelRaster({
    required this.ifdOffset,
    required this.width,
    required this.height,
    required this.tileWidth,
    required this.tileHeight,
    required this.compression,
    required this.samplesPerPixel,
    required this.predictor,
    required this.photometricInterpretation,
    required this.tileOffsets,
    required this.tileByteCounts,
    this.jpegTables,
    this.iccProfile,
    this.colorMap,
    this.displayColor,
    required this.channelInfo,
  })  : tilesAcross = (width + tileWidth - 1) ~/ tileWidth,
        tilesDown = (height + tileHeight - 1) ~/ tileHeight;

  Future<Uint8List?> readTile(
    SvsFile svs,
    int tileX,
    int tileY, {
    CancellationToken? cancelToken,
  }) async {
    if (tileX < 0 || tileX >= tilesAcross || tileY < 0 || tileY >= tilesDown) {
      return null;
    }
    final tileIndex = tileY * tilesAcross + tileX;
    if (tileIndex >= tileOffsets.length) return null;

    final offset = tileOffsets[tileIndex];
    final byteCount = tileIndex < tileByteCounts.length ? tileByteCounts[tileIndex] : 0;
    if (offset == 0 || byteCount == 0) return Uint8List(0);

    return svs.readBytesAt(offset, byteCount, cancelToken: cancelToken);
  }
}

/// An associated image (macro, label, barcode, thumbnail). Can be tiled or stripped.
class LeicaAssociatedRaster {
  final String type;
  final int ifdOffset;
  final int width;
  final int height;
  final int? tileWidth;
  final int? tileHeight;
  final int compression;
  final int samplesPerPixel;
  final int predictor;
  final int photometricInterpretation;
  final bool isTiled;
  final List<int> tileOffsets;
  final List<int> tileByteCounts;
  final List<int> stripOffsets;
  final List<int> stripByteCounts;
  final int rowsPerStrip;
  final Uint8List? jpegTables;
  final List<int>? colorMap;
  final int? displayColor;

  LeicaAssociatedRaster({
    required this.type,
    required this.ifdOffset,
    required this.width,
    required this.height,
    this.tileWidth,
    this.tileHeight,
    required this.compression,
    required this.samplesPerPixel,
    required this.predictor,
    required this.photometricInterpretation,
    required this.isTiled,
    this.tileOffsets = const [],
    this.tileByteCounts = const [],
    this.stripOffsets = const [],
    this.stripByteCounts = const [],
    this.rowsPerStrip = 0,
    this.jpegTables,
    this.colorMap,
    this.displayColor,
  });

  SvsImageInfo info(String key) {
    return SvsImageInfo(
      type: key,
      width: width,
      height: height,
      tileWidth: tileWidth,
      tileHeight: tileHeight,
      compression: compression == 7
          ? 'JPEG'
          : (compression == 8 || compression == 32946 ? 'Deflate' : 'Raw'),
      properties: const {},
      displayColor: displayColor,
    );
  }

  Future<img.Image?> readImageDecoded(
    SvsFile svs, {
    bool applyColorScheme = true,
    bool applyDisplayColor = true,
    int? displayColor,
    CancellationToken? cancelToken,
  }) async {
    if (width <= 0 || height <= 0 || cancelToken?.isCancelled == true) return null;

    if (isTiled && tileWidth != null && tileHeight != null && tileOffsets.isNotEmpty) {
      final tW = tileWidth!;
      final tH = tileHeight!;
      final across = (width + tW - 1) ~/ tW;
      final down = (height + tH - 1) ~/ tH;

      final out = img.Image(width: width, height: height, numChannels: 3);
      out.clear(img.ColorRgb8(255, 255, 255));

      for (var ty = 0; ty < down; ty++) {
        for (var tx = 0; tx < across; tx++) {
          if (cancelToken?.isCancelled == true) return null;
          final idx = ty * across + tx;
          if (idx >= tileOffsets.length) continue;
          final offset = tileOffsets[idx];
          final bytes = idx < tileByteCounts.length ? tileByteCounts[idx] : 0;
          if (offset == 0 || bytes == 0) continue;

          final rawTile = await svs.readBytesAt(offset, bytes, cancelToken: cancelToken);
          if (rawTile.isEmpty) continue;

          final tileImg = _decodeTile(
            rawBytes: rawTile,
            tileWidth: tW,
            tileHeight: tH,
            compression: compression,
            samplesPerPixel: samplesPerPixel,
            predictor: predictor,
            photometricInterpretation: photometricInterpretation,
            jpegTables: jpegTables,
            colorMap: colorMap,
            applyColorScheme: applyColorScheme,
          );
          if (tileImg == null) continue;

          final dstX = tx * tW;
          final dstY = ty * tH;
          final copyW = math.min(tileImg.width, width - dstX);
          final copyH = math.min(tileImg.height, height - dstY);

          if (copyW > 0 && copyH > 0) {
            img.compositeImage(
              out,
              tileImg,
              srcX: 0,
              srcY: 0,
              srcW: copyW,
              srcH: copyH,
              dstX: dstX,
              dstY: dstY,
            );
          }
        }
      }

      final effColor = displayColor ?? this.displayColor;
      if (applyDisplayColor && effColor != null && effColor != 0) {
        return _applyDisplayColor(out, effColor);
      }
      return out;
    }

    // Stripped image
    if (stripOffsets.isNotEmpty && stripByteCounts.isNotEmpty) {
      final rawStrips = <Uint8List>[];
      for (var i = 0; i < stripOffsets.length; i++) {
        final off = stripOffsets[i];
        final len = i < stripByteCounts.length ? stripByteCounts[i] : 0;
        if (off == 0 || len == 0) continue;
        final sBytes = await svs.readBytesAt(off, len, cancelToken: cancelToken);
        if (sBytes.isNotEmpty) {
          rawStrips.add(sBytes);
        }
      }
      if (rawStrips.isEmpty) return null;

      // Single strip JPEG
      if (rawStrips.length == 1) {
        final data = jpegTables != null
            ? _combineJpeg(rawStrips[0], jpegTables!)
            : rawStrips[0];
        try {
          return img.decodeImage(data);
        } catch (_) {}
      }

      final builder = BytesBuilder();
      for (final s in rawStrips) {
        builder.add(s);
      }
      final allBytes = builder.takeBytes();
      try {
        return img.decodeImage(allBytes);
      } catch (_) {}
    }

    return null;
  }

  Future<Uint8List?> readImage(
    SvsFile svs, {
    CancellationToken? cancelToken,
  }) async {
    // If stripped and single strip JPEG, return raw bytes directly
    if (!isTiled && stripOffsets.length == 1 && compression == 7) {
      final off = stripOffsets[0];
      final len = stripByteCounts[0];
      final bytes = await svs.readBytesAt(off, len, cancelToken: cancelToken);
      if (bytes.isNotEmpty) {
        if (jpegTables != null) {
          return _combineJpeg(bytes, jpegTables!);
        }
        return bytes;
      }
    }

    final decoded = await readImageDecoded(svs, cancelToken: cancelToken);
    if (decoded == null) return null;
    return Uint8List.fromList(img.encodeJpg(decoded, quality: 90));
  }
}

// ---------------------------------------------------------------------------
// Helpers: tile decoding, color tinting, window/level, and JPEG manipulation
// ---------------------------------------------------------------------------

img.Image? _decodeTile({
  required Uint8List rawBytes,
  required int tileWidth,
  required int tileHeight,
  required int compression,
  required int samplesPerPixel,
  required int predictor,
  required int photometricInterpretation,
  Uint8List? jpegTables,
  List<int>? colorMap,
  bool applyColorScheme = true,
}) {
  if (rawBytes.isEmpty) return null;

  // 1. JPEG
  if (compression == 7) {
    Uint8List data = rawBytes;
    if (jpegTables != null && jpegTables.isNotEmpty) {
      data = _combineJpeg(rawBytes, jpegTables);
    }
    try {
      final decoded = img.decodeJpg(data);
      if (decoded != null) return decoded;
    } catch (_) {}
  }

  // 2. Deflate / zlib
  if (compression == 8 || compression == 32946) {
    try {
      final decompressed = zlib.decode(rawBytes);
      return _bytesToImage(
        Uint8List.fromList(decompressed),
        tileWidth,
        tileHeight,
        samplesPerPixel,
        photometricInterpretation,
        colorMap,
      );
    } catch (_) {}
  }

  // 3. Raw uncompressed
  if (compression == 1) {
    return _bytesToImage(
      rawBytes,
      tileWidth,
      tileHeight,
      samplesPerPixel,
      photometricInterpretation,
      colorMap,
    );
  }

  // 4. JPEG 2000
  if (compression == 33003 || compression == 33005) {
    try {
      final jpx = JpxImage();
      jpx.parse(rawBytes);
      if (jpx.width > 0 && jpx.height > 0 && jpx.tiles.isNotEmpty) {
        if (jpx.tiles.length == 1) {
          return img.Image.fromBytes(
            width: jpx.width,
            height: jpx.height,
            bytes: jpx.tiles[0].items.buffer,
            numChannels: 4,
            order: img.ChannelOrder.rgba,
          );
        }
      }
    } catch (_) {}
  }

  // Generic fallback: image package decode
  try {
    return img.decodeImage(rawBytes);
  } catch (_) {}

  return null;
}

img.Image _bytesToImage(
  Uint8List bytes,
  int width,
  int height,
  int samples,
  int photoInterp,
  List<int>? colorMap,
) {
  final out = img.Image(width: width, height: height, numChannels: samples >= 3 ? 3 : 1);
  if (samples == 1) {
    final count = math.min(width * height, bytes.length);
    for (var i = 0; i < count; i++) {
      var v = bytes[i];
      if (photoInterp == 0) v = 255 - v; // WhiteIsZero
      out.setPixelRgb(i % width, i ~/ width, v, v, v);
    }
  } else if (samples >= 3) {
    final count = math.min(width * height, bytes.length ~/ samples);
    for (var i = 0; i < count; i++) {
      final src = i * samples;
      out.setPixelRgb(
        i % width,
        i ~/ width,
        bytes[src],
        bytes[src + 1],
        bytes[src + 2],
      );
    }
  }
  return out;
}

Uint8List _extractIntensity(
  img.Image image, {
  double? windowCenter,
  double? windowWidth,
  bool autoWindow = false,
}) {
  final pixelCount = image.width * image.height;
  final out = Uint8List(pixelCount);

  var minVal = 255.0;
  var maxVal = 0.0;
  var idx = 0;

  for (final p in image) {
    final v = image.numChannels == 1
        ? p.r.toDouble()
        : (0.299 * p.r + 0.587 * p.g + 0.114 * p.b);
    if (v < minVal) minVal = v;
    if (v > maxVal) maxVal = v;
    out[idx++] = v.toInt().clamp(0, 255);
  }

  if (autoWindow && maxVal > minVal) {
    windowCenter = (minVal + maxVal) / 2.0;
    windowWidth = maxVal - minVal;
  }

  if (windowCenter != null && windowWidth != null && windowWidth > 0) {
    final c = windowCenter;
    final w = windowWidth;
    for (var i = 0; i < pixelCount; i++) {
      final val = out[i].toDouble();
      final adjusted = ((val - (c - 0.5)) / (w - 1.0) + 0.5) * 255.0;
      out[i] = adjusted.clamp(0.0, 255.0).round();
    }
  }

  return out;
}

img.Image _applyWindowLevel(img.Image image, double center, double width) {
  final out = image.clone();
  final c = center;
  final w = width;
  for (final p in out) {
    final r = (((p.r - (c - 0.5)) / (w - 1.0) + 0.5) * 255.0).clamp(0.0, 255.0);
    final g = (((p.g - (c - 0.5)) / (w - 1.0) + 0.5) * 255.0).clamp(0.0, 255.0);
    final b = (((p.b - (c - 0.5)) / (w - 1.0) + 0.5) * 255.0).clamp(0.0, 255.0);
    p.r = r;
    p.g = g;
    p.b = b;
  }
  return out;
}

img.Image _applyAutoWindow(img.Image image) {
  var minVal = 255.0;
  var maxVal = 0.0;
  for (final p in image) {
    final v = image.numChannels == 1 ? p.r : math.max(p.r, math.max(p.g, p.b));
    if (v < minVal) minVal = v.toDouble();
    if (v > maxVal) maxVal = v.toDouble();
  }
  if (maxVal <= minVal) return image;
  return _applyWindowLevel(image, (minVal + maxVal) / 2.0, maxVal - minVal);
}

img.Image _applyDisplayColor(img.Image image, int color) {
  final rScale = ((color >> 16) & 0xFF) / 255.0;
  final gScale = ((color >> 8) & 0xFF) / 255.0;
  final bScale = (color & 0xFF) / 255.0;

  final out = img.Image(width: image.width, height: image.height, numChannels: 3);
  for (final p in image) {
    final intensity = image.numChannels == 1
        ? p.r
        : (0.299 * p.r + 0.587 * p.g + 0.114 * p.b);
    out.setPixelRgb(
      p.x,
      p.y,
      (intensity * rScale).clamp(0.0, 255.0).round(),
      (intensity * gScale).clamp(0.0, 255.0).round(),
      (intensity * bScale).clamp(0.0, 255.0).round(),
    );
  }
  return out;
}

Uint8List _combineJpeg(Uint8List jpegBytes, Uint8List jpegTables) {
  int tablesStart = 0;
  if (jpegTables.length >= 2 && jpegTables[0] == 0xFF && jpegTables[1] == 0xD8) {
    tablesStart = 2;
  }
  int tablesEnd = jpegTables.length;
  if (tablesEnd >= 2 && jpegTables[tablesEnd - 2] == 0xFF && jpegTables[tablesEnd - 1] == 0xD9) {
    tablesEnd -= 2;
  }

  final tablesPayload = jpegTables.sublist(tablesStart, tablesEnd);
  final bb = BytesBuilder();
  if (jpegBytes.length >= 2 && jpegBytes[0] == 0xFF && jpegBytes[1] == 0xD8) {
    bb.add(jpegBytes.sublist(0, 2));
    bb.add(tablesPayload);
    bb.add(jpegBytes.sublist(2));
  } else {
    bb.add([0xFF, 0xD8]);
    bb.add(tablesPayload);
    bb.add(jpegBytes);
  }
  return bb.takeBytes();
}

// ---------------------------------------------------------------------------
// Factory / loader for Leica SCN
// ---------------------------------------------------------------------------

class LeicaIfdData {
  final int offset;
  final int width;
  final int height;
  final int? tileWidth;
  final int? tileHeight;
  final int compression;
  final int samplesPerPixel;
  final int predictor;
  final int photometricInterpretation;
  final List<int> tileOffsets;
  final List<int> tileByteCounts;
  final List<int> stripOffsets;
  final List<int> stripByteCounts;
  final int rowsPerStrip;
  final Uint8List? jpegTables;
  final Uint8List? iccProfile;
  final List<int>? colorMap;
  final int? displayColor;
  final String? description;

  const LeicaIfdData({
    required this.offset,
    required this.width,
    required this.height,
    this.tileWidth,
    this.tileHeight,
    required this.compression,
    required this.samplesPerPixel,
    required this.predictor,
    required this.photometricInterpretation,
    this.tileOffsets = const [],
    this.tileByteCounts = const [],
    this.stripOffsets = const [],
    this.stripByteCounts = const [],
    this.rowsPerStrip = 0,
    this.jpegTables,
    this.iccProfile,
    this.colorMap,
    this.displayColor,
    this.description,
  });

  bool get isTiled => tileWidth != null && tileHeight != null && tileOffsets.isNotEmpty;
}

Future<List<int>> readAllTiffIfdOffsets(
  RandomAccessFile raf,
  int firstIfdOffset,
  Endian endian,
  bool isBigTiff,
) async {
  final ifdOffsets = <int>[];
  var currentOffset = firstIfdOffset;
  final visited = <int>{};
  final fileLen = await raf.length();

  while (currentOffset > 0 && currentOffset < fileLen && !visited.contains(currentOffset)) {
    visited.add(currentOffset);
    final header = await _readLeicaIfdHeader(raf, currentOffset, endian, isBigTiff);
    if (header == null) break;
    ifdOffsets.add(currentOffset);
    currentOffset = await _readLeicaNextIfdOffset(raf, header.nextIfdOffsetPos, endian, isBigTiff);
  }

  return ifdOffsets;
}

Future<Map<int, LeicaIfdData>> _discoverAllTiffIfds(
  RandomAccessFile raf,
  Endian endian,
  bool isBigTiff, [
  Uint8List? globalJpegTables,
]) async {
  final fileLen = await raf.length();
  final discovered = <int, LeicaIfdData>{};
  final chunkSize = 8 * 1024 * 1024;
  var fileOffset = 0;
  final currentRafPos = await raf.position();

  while (fileOffset < fileLen) {
    final readLen = math.min(chunkSize, fileLen - fileOffset);
    await raf.setPosition(fileOffset);
    final bytes = await raf.read(readLen);
    final bd = ByteData.sublistView(bytes);

    for (var pos = 0; pos <= bytes.length - (isBigTiff ? 28 : 14); pos += 2) {
      final numEntries = isBigTiff
          ? bd.getUint64(pos, endian)
          : bd.getUint16(pos, endian);
      if (numEntries >= 8 && numEntries <= 60) {
        final entrySize = isBigTiff ? 20 : 12;
        if (pos + (isBigTiff ? 8 : 2) + numEntries * entrySize <= bytes.length) {
          var isValid = true;
          var prevTag = -1;
          for (var e = 0; e < numEntries; e++) {
            final ePos = pos + (isBigTiff ? 8 : 2) + e * entrySize;
            final tag = bd.getUint16(ePos, endian);
            final type = bd.getUint16(ePos + 2, endian);
            if (tag <= prevTag || type < 1 || type > 18) {
              isValid = false;
              break;
            }
            prevTag = tag;
          }
          if (isValid) {
            final actualOffset = fileOffset + pos;
            if (!discovered.containsKey(actualOffset)) {
              final ifd = await readLeicaIfdData(raf, actualOffset, endian, isBigTiff, globalJpegTables);
              if (ifd != null && ifd.width > 0 && ifd.height > 0) {
                discovered[actualOffset] = ifd;
              }
            }
          }
        }
      }
    }

    fileOffset += readLen - 1024;
    if (fileOffset + 1024 >= fileLen) break;
  }

  await raf.setPosition(currentRafPos);
  return discovered;
}

Future<LeicaIfdData?> readLeicaIfdData(
  RandomAccessFile raf,
  int ifdOffset,
  Endian endian,
  bool isBigTiff, [
  Uint8List? globalJpegTables,
]) async {
  final header = await _readLeicaIfdHeader(raf, ifdOffset, endian, isBigTiff);
  if (header == null) return null;

  int width = 0;
  int height = 0;
  int? tileWidth;
  int? tileHeight;
  int compression = 1;
  int samplesPerPixel = 3;
  int predictor = 1;
  int photometricInterpretation = 2;
  int rowsPerStrip = 0;
  List<int> tileOffsets = [];
  List<int> tileByteCounts = [];
  List<int> stripOffsets = [];
  List<int> stripByteCounts = [];
  Uint8List? jpegTables = globalJpegTables;
  Uint8List? iccProfile;
  List<int>? colorMap;
  int? displayColor;
  String? description;

  for (var i = 0; i < header.numEntries; i++) {
    final entry = await _readLeicaIfdEntry(raf, endian, isBigTiff);
    if (entry == null) break;

    switch (entry.tag) {
      case 256: // ImageWidth
        width = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 257: // ImageLength
        height = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 259: // Compression
        compression = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 262: // PhotometricInterpretation
        photometricInterpretation = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 270: // ImageDescription
        description = await _readLeicaTiffString(raf, entry.count, entry.valueOffset, inlineMaxBytes: entry.inlineMaxBytes, entryBd: entry.entryBd, offsetInEntry: entry.offsetInEntry);
        if (description != null) {
          displayColor = _parseDisplayColorFromDesc(description);
        }
      case 273: // StripOffsets
        stripOffsets = await _readLeicaTiffArray(raf, entry.dataType, entry.count, entry.valueOffset, endian, inlineMaxBytes: entry.inlineMaxBytes, entryBd: entry.entryBd, offsetInEntry: entry.offsetInEntry);
      case 277: // SamplesPerPixel
        samplesPerPixel = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 278: // RowsPerStrip
        rowsPerStrip = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 279: // StripByteCounts
        stripByteCounts = await _readLeicaTiffArray(raf, entry.dataType, entry.count, entry.valueOffset, endian, inlineMaxBytes: entry.inlineMaxBytes, entryBd: entry.entryBd, offsetInEntry: entry.offsetInEntry);
      case 317: // Predictor
        predictor = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 320: // ColorMap
        colorMap = await _readLeicaTiffArray(raf, entry.dataType, entry.count, entry.valueOffset, endian, inlineMaxBytes: entry.inlineMaxBytes, entryBd: entry.entryBd, offsetInEntry: entry.offsetInEntry);
      case 322: // TileWidth
        tileWidth = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 323: // TileLength
        tileHeight = _readLeicaTiffValue(entry.dataType, entry.count, entry.valueOffset, entry.entryBd, entry.offsetInEntry, endian);
      case 324: // TileOffsets
        tileOffsets = await _readLeicaTiffArray(raf, entry.dataType, entry.count, entry.valueOffset, endian, inlineMaxBytes: entry.inlineMaxBytes, entryBd: entry.entryBd, offsetInEntry: entry.offsetInEntry);
      case 325: // TileByteCounts
        tileByteCounts = await _readLeicaTiffArray(raf, entry.dataType, entry.count, entry.valueOffset, endian, inlineMaxBytes: entry.inlineMaxBytes, entryBd: entry.entryBd, offsetInEntry: entry.offsetInEntry);
      case 347: // JPEGTables
        final currentPos = await raf.position();
        await raf.setPosition(entry.valueOffset);
        jpegTables = await raf.read(entry.count);
        await raf.setPosition(currentPos);
      case 34675: // ICCProfile
        final currentPos = await raf.position();
        await raf.setPosition(entry.valueOffset);
        iccProfile = await raf.read(entry.count);
        await raf.setPosition(currentPos);
    }
  }

  final fileLen = await raf.length();
  var needsOffsetRecovery = false;

  if (tileOffsets.isNotEmpty) {
    if (tileOffsets[0] <= 0 || tileOffsets[0] >= fileLen) {
      needsOffsetRecovery = true;
    } else if (compression == 7 || compression == 6 || compression == 33003 || compression == 33005) {
      final curPos = await raf.position();
      await raf.setPosition(tileOffsets[0]);
      final checkBytes = await raf.read(2);
      await raf.setPosition(curPos);
      if (checkBytes.length < 2 || !(checkBytes[0] == 0xFF && checkBytes[1] == 0xD8)) {
        // If count == 1, valueOffset might have been a pointer to an external array instead of inline
        if (tileOffsets.length == 1) {
          final candPtr = tileOffsets[0];
          if (candPtr > 0 && candPtr + (isBigTiff ? 8 : 4) <= fileLen) {
            await raf.setPosition(candPtr);
            final ptrBytes = await raf.read(isBigTiff ? 8 : 4);
            await raf.setPosition(curPos);
            final extOffset = isBigTiff
                ? ByteData.sublistView(ptrBytes).getUint64(0, endian)
                : ByteData.sublistView(ptrBytes).getUint32(0, endian);
            if (extOffset > 0 && extOffset + 2 <= fileLen) {
              await raf.setPosition(extOffset);
              final extCheck = await raf.read(2);
              await raf.setPosition(curPos);
              if (extCheck.length >= 2 && extCheck[0] == 0xFF && extCheck[1] == 0xD8) {
                tileOffsets = [extOffset];
                if (tileByteCounts.length == 1 && tileByteCounts[0] > 0 && tileByteCounts[0] + (isBigTiff ? 8 : 4) <= fileLen) {
                  await raf.setPosition(tileByteCounts[0]);
                  final cntBytes = await raf.read(isBigTiff ? 8 : 4);
                  await raf.setPosition(curPos);
                  final extCount = isBigTiff
                      ? ByteData.sublistView(cntBytes).getUint64(0, endian)
                      : ByteData.sublistView(cntBytes).getUint32(0, endian);
                  if (extCount > 0) tileByteCounts = [extCount];
                }
              } else {
                needsOffsetRecovery = true;
              }
            } else {
              needsOffsetRecovery = true;
            }
          } else {
            needsOffsetRecovery = true;
          }
        } else {
          needsOffsetRecovery = true;
        }
      }
    }
  }

  // Strategy 1: Check if tiles immediately precede the IFD (firmware offset shift bug)
  if (needsOffsetRecovery && tileByteCounts.isNotEmpty && tileOffsets.isNotEmpty) {
    var totalBytes = 0;
    for (final c in tileByteCounts) {
      totalBytes += c;
    }
    final candidateStart = ifdOffset - totalBytes;
    if (candidateStart > 0 && candidateStart < fileLen) {
      final curPos = await raf.position();
      await raf.setPosition(candidateStart);
      final sig = await raf.read(2);
      await raf.setPosition(curPos);
      if (sig.length >= 2 && sig[0] == 0xFF && sig[1] == 0xD8) {
        final shift = tileOffsets[0] - candidateStart;
        tileOffsets = tileOffsets.map((o) => o - shift).toList();
        needsOffsetRecovery = false;
      }
    }
  }

  // Strategy 2: Contiguous table recovery right after IFD entries
  if (needsOffsetRecovery && tileOffsets.isNotEmpty) {
    final contiguousStart = ifdOffset + (isBigTiff ? 8 : 2) + header.numEntries * (isBigTiff ? 20 : 12) + (isBigTiff ? 8 : 4);
    final elemSize = isBigTiff ? 8 : 4;
    final dataType = isBigTiff ? 16 : 4;
    if (tileByteCounts.isNotEmpty && contiguousStart + (tileByteCounts.length + tileOffsets.length) * elemSize <= fileLen) {
      final tryCounts1 = await _readLeicaTiffArray(raf, dataType, tileByteCounts.length, contiguousStart, endian);
      final tryOffsets1 = await _readLeicaTiffArray(raf, dataType, tileOffsets.length, contiguousStart + tileByteCounts.length * elemSize, endian);
      if (tryOffsets1.isNotEmpty && tryOffsets1[0] > 0 && tryOffsets1[0] < fileLen) {
        tileByteCounts = tryCounts1;
        tileOffsets = tryOffsets1;
        needsOffsetRecovery = false;
      } else {
        final tryOffsets2 = await _readLeicaTiffArray(raf, dataType, tileOffsets.length, contiguousStart, endian);
        final tryCounts2 = await _readLeicaTiffArray(raf, dataType, tileByteCounts.length, contiguousStart + tileOffsets.length * elemSize, endian);
        if (tryOffsets2.isNotEmpty && tryOffsets2[0] > 0 && tryOffsets2[0] < fileLen) {
          tileOffsets = tryOffsets2;
          tileByteCounts = tryCounts2;
          needsOffsetRecovery = false;
        }
      }
    }
  }

  // Check again after Strategy 2 in case recovered tables also have candidateStart shift
  if (needsOffsetRecovery && tileByteCounts.isNotEmpty && tileOffsets.isNotEmpty) {
    var totalBytes = 0;
    for (final c in tileByteCounts) {
      totalBytes += c;
    }
    final candidateStart = ifdOffset - totalBytes;
    if (candidateStart > 0 && candidateStart < fileLen) {
      final curPos = await raf.position();
      await raf.setPosition(candidateStart);
      final sig = await raf.read(2);
      await raf.setPosition(curPos);
      if (sig.length >= 2 && sig[0] == 0xFF && sig[1] == 0xD8) {
        final shift = tileOffsets[0] - candidateStart;
        tileOffsets = tileOffsets.map((o) => o - shift).toList();
      }
    }
  }

  return LeicaIfdData(
    offset: ifdOffset,
    width: width,
    height: height,
    tileWidth: tileWidth,
    tileHeight: tileHeight,
    compression: compression,
    samplesPerPixel: samplesPerPixel,
    predictor: predictor,
    photometricInterpretation: photometricInterpretation,
    tileOffsets: tileOffsets,
    tileByteCounts: tileByteCounts,
    stripOffsets: stripOffsets,
    stripByteCounts: stripByteCounts,
    rowsPerStrip: rowsPerStrip,
    jpegTables: jpegTables,
    iccProfile: iccProfile,
    colorMap: colorMap,
    displayColor: displayColor,
    description: description,
  );
}

int? _parseDisplayColorFromDesc(String desc) {
  final lines = desc.split(RegExp(r'[|\n\r]'));
  for (var line in lines) {
    line = line.trim();
    if (line.startsWith('DisplayColor')) {
      final parts = line.split('=');
      if (parts.length >= 2) {
        final val = parts[1].trim();
        final asInt = int.tryParse(val);
        if (asInt != null) return asInt;
        return parseColorValue(val);
      }
    }
  }
  return null;
}

/// Builds and initializes a [LeicaSlideFile] from open TIFF [raf].
/// Returns `null` if the slide is not a valid Leica SCN file.
Future<LeicaSlideFile?> openLeicaScnFile(
  RandomAccessFile raf,
  String? path,
  Endian endian,
  int firstIfdOffset,
  bool isBigTiff,
  int maxConcurrency, {
  Object? activeChannel,
  List<DicomChannelBlend>? compositeChannels,
  double? windowCenter,
  double? windowWidth,
  bool autoWindowLevel = false,
}) async {
  final ifdOffsets = await readAllTiffIfdOffsets(raf, firstIfdOffset, endian, isBigTiff);
  if (ifdOffsets.isEmpty) return null;

  final ifdPool = <int, LeicaIfdData>{};
  Map<int, LeicaIfdData>? discoveredIfds;

  // Read IFD 0 to inspect ImageDescription
  final ifd0 = await readLeicaIfdData(raf, ifdOffsets[0], endian, isBigTiff);
  if (ifd0 == null || ifd0.description == null) return null;
  ifdPool[ifdOffsets[0]] = ifd0;

  final collection = LeicaScnCollection.parseXml(ifd0.description!);
  if (collection == null) return null;

  // Global JPEG tables if present
  Uint8List? globalJpegTables = ifd0.jpegTables;
  if (globalJpegTables == null) {
    for (final off in ifdOffsets) {
      final data = await readLeicaIfdData(raf, off, endian, isBigTiff);
      if (data?.jpegTables != null && data!.jpegTables!.isNotEmpty) {
        globalJpegTables = data.jpegTables;
        break;
      }
    }
  }

  // 1. Separate Macro images vs Tissue images
  final macroImages = <LeicaScnImage>[];
  final nonMacroImages = <LeicaScnImage>[];

  for (final img in collection.images) {
    if (img.isMacro(collection)) {
      macroImages.add(img);
    } else {
      nonMacroImages.add(img);
    }
  }

  // 2. Group non-macro images into views
  final viewGroups = <List<LeicaScnImage>>[];
  for (final img in nonMacroImages) {
    var added = false;
    for (final group in viewGroups) {
      if (group.first.sameView(img)) {
        group.add(img);
        added = true;
        break;
      }
    }
    if (!added) {
      viewGroups.add([img]);
    }
  }

  // Select primary tissue view group (largest area)
  List<LeicaScnImage> primaryViewGroup;
  if (viewGroups.isEmpty) {
    primaryViewGroup = macroImages.isNotEmpty ? [macroImages.first] : [];
  } else {
    viewGroups.sort((a, b) {
      final areaA = a.first.viewSizeX > 0 && a.first.viewSizeY > 0
          ? a.first.viewSizeX * a.first.viewSizeY
          : a.first.pixelsSizeX * a.first.pixelsSizeY;
      final areaB = b.first.viewSizeX > 0 && b.first.viewSizeY > 0
          ? b.first.viewSizeX * b.first.viewSizeY
          : b.first.pixelsSizeX * b.first.pixelsSizeY;
      return areaB.compareTo(areaA);
    });
    primaryViewGroup = viewGroups.first;
  }

  // 3. Extract channels
  final channels = <DicomChannelInfo>[];
  final distinctC = primaryViewGroup.isNotEmpty
      ? (primaryViewGroup.first.dimensions.map((d) => d.c).toSet().toList()..sort())
      : <int>[];

  final isFluorescentSlide = primaryViewGroup.any((img) => img.isFluorescence) ||
      distinctC.length > 1 ||
      (primaryViewGroup.length > 1 &&
          primaryViewGroup.any((img) =>
              img.illuminationSource?.toLowerCase().contains('fluorescen') == true ||
              img.channels.isNotEmpty));

  if (!isFluorescentSlide) {
    // Brightfield slide: strictly one channel, no pseudo-channels
    final prime = primaryViewGroup.firstOrNull;
    final def = prime?.channels.firstOrNull;
    final name = def?.name ?? 'Brightfield';
    channels.add(DicomChannelInfo(
      index: 0,
      id: def?.id ?? '0',
      name: name,
      description: def?.illuminationSource ?? prime?.illuminationSource ?? 'brightfield',
      displayColor: def?.color,
      illuminationWaveLength: def?.wavelength,
    ));
  } else if (primaryViewGroup.length > 1) {
    // Multiple fluorescence images sharing the same view -> each image is a channel
    for (var i = 0; i < primaryViewGroup.length; i++) {
      final img = primaryViewGroup[i];
      final explicitDef = img.channels.firstOrNull;
      final name = explicitDef?.name ?? (img.name.isNotEmpty ? img.name : 'Channel $i');
      final wl = explicitDef?.wavelength;
      final color = explicitDef?.color ??
          parseColorValue(img.name) ??
          inferChannelColor(name, wl, i);
      channels.add(DicomChannelInfo(
        index: i,
        id: explicitDef?.id ?? '$i',
        name: name,
        description: explicitDef?.illuminationSource ?? img.illuminationSource,
        displayColor: color,
        illuminationWaveLength: wl,
      ));
    }
  } else if (primaryViewGroup.isNotEmpty) {
    final img = primaryViewGroup.first;
    if (distinctC.length > 1) {
      for (var i = 0; i < distinctC.length; i++) {
        final cVal = distinctC[i];
        final explicitDef = (cVal >= 0 && cVal < img.channels.length) ? img.channels[cVal] : null;
        final name = explicitDef?.name ?? 'Channel $cVal';
        final wl = explicitDef?.wavelength;
        final color = explicitDef?.color ?? inferChannelColor(name, wl, i);
        channels.add(DicomChannelInfo(
          index: i,
          id: explicitDef?.id ?? '$cVal',
          name: name,
          description: explicitDef?.illuminationSource ?? img.illuminationSource,
          displayColor: color,
          illuminationWaveLength: wl,
        ));
      }
    } else if (img.channels.length > 1) {
      for (var i = 0; i < img.channels.length; i++) {
        final def = img.channels[i];
        final color = def.color ?? inferChannelColor(def.name, def.wavelength, i);
        channels.add(DicomChannelInfo(
          index: i,
          id: def.id,
          name: def.name,
          description: def.illuminationSource ?? img.illuminationSource,
          displayColor: color,
          illuminationWaveLength: def.wavelength,
        ));
      }
    } else {
      final def = img.channels.firstOrNull;
      final name = def?.name ?? (img.name.isNotEmpty ? img.name : 'Brightfield');
      final color = def?.color;
      channels.add(DicomChannelInfo(
        index: 0,
        id: def?.id ?? '0',
        name: name,
        description: def?.illuminationSource ?? img.illuminationSource,
        displayColor: color,
        illuminationWaveLength: def?.wavelength,
      ));
    }
  }

  // 4. Build slide properties
  final properties = <String, String>{};
  properties['Vendor'] = 'Leica';
  properties['vendor'] = 'leica';
  properties['openslide.vendor'] = 'leica';
  if (collection.barcode != null && collection.barcode!.isNotEmpty) {
    properties['leica.barcode'] = collection.barcode!;
    properties['barcode'] = collection.barcode!;
  }
  final primeImg = primaryViewGroup.firstOrNull;
  if (primeImg != null) {
    if (primeImg.creationDate != null) properties['leica.creation-date'] = primeImg.creationDate!;
    if (primeImg.deviceModel != null) properties['leica.device-model'] = primeImg.deviceModel!;
    if (primeImg.deviceVersion != null) properties['leica.device-version'] = primeImg.deviceVersion!;
    if (primeImg.illuminationSource != null) properties['leica.illumination-source'] = primeImg.illuminationSource!;
    if (primeImg.objective != null) {
      properties['leica.objective'] = primeImg.objective!;
      properties['AppMag'] = primeImg.objective!;
      properties['openslide.objective-power'] = primeImg.objective!;
    }
    if (primeImg.numericalAperture != null) properties['leica.aperture'] = primeImg.numericalAperture!;
  }

  final slide = LeicaSlideFile(
    raf,
    endian,
    firstIfdOffset,
    isBigTiff,
    path,
    maxConcurrency,
    collection: collection,
    channels: List.unmodifiable(channels),
    properties: properties,
  );

  // 5. Build Pyramid Levels
  if (!isFluorescentSlide) {
    // Brightfield:
    // Gather all dimensions across primary view images (z == 0)
    final tissueDims = <LeicaScnDimension>[];
    for (final img in primaryViewGroup) {
      for (final dim in img.dimensions) {
        if (dim.z == 0 && dim.sizeX > 0 && dim.sizeY > 0) {
          tissueDims.add(dim);
        }
      }
    }
    tissueDims.sort((a, b) => b.sizeX.compareTo(a.sizeX));
    final uniqueDims = <LeicaScnDimension>[];
    for (final dim in tissueDims) {
      if (!uniqueDims.any((d) => d.sizeX == dim.sizeX && d.sizeY == dim.sizeY)) {
        uniqueDims.add(dim);
      }
    }

    for (final dim in uniqueDims) {
      LeicaIfdData? ifd;
      int? resolvedOffset;

      if (dim.ifd < ifdOffsets.length) {
        final candOffset = ifdOffsets[dim.ifd];
        final candIfd = ifdPool[candOffset] ?? await readLeicaIfdData(raf, candOffset, endian, isBigTiff, globalJpegTables);
        if (candIfd != null) {
          ifdPool[candOffset] = candIfd;
          if (candIfd.width == dim.sizeX && candIfd.height == dim.sizeY) {
            ifd = candIfd;
            resolvedOffset = candOffset;
          }
        }
      }

      if (ifd == null) {
        discoveredIfds ??= await _discoverAllTiffIfds(raf, endian, isBigTiff, globalJpegTables);
        ifdPool.addAll(discoveredIfds);
        for (final entry in discoveredIfds.entries) {
          if (entry.value.width == dim.sizeX && entry.value.height == dim.sizeY) {
            ifd = entry.value;
            resolvedOffset = entry.key;
            break;
          }
        }
      }

      if (ifd == null || resolvedOffset == null) continue;

      final w = dim.sizeX > 0 ? dim.sizeX : ifd.width;
      final h = dim.sizeY > 0 ? dim.sizeY : ifd.height;
      final tileW = ifd.tileWidth != null && ifd.tileWidth! > 0 ? ifd.tileWidth! : 512;
      final tileH = ifd.tileHeight != null && ifd.tileHeight! > 0 ? ifd.tileHeight! : 512;

      final chInfo = channels.first;
      final levelChannels = <int, LeicaChannelRaster>{
        0: LeicaChannelRaster(
          ifdOffset: resolvedOffset,
          width: w,
          height: h,
          tileWidth: tileW,
          tileHeight: tileH,
          compression: ifd.compression,
          samplesPerPixel: ifd.samplesPerPixel,
          predictor: ifd.predictor,
          photometricInterpretation: ifd.photometricInterpretation,
          tileOffsets: ifd.tileOffsets,
          tileByteCounts: ifd.tileByteCounts,
          jpegTables: ifd.jpegTables,
          iccProfile: ifd.iccProfile,
          colorMap: ifd.colorMap,
          displayColor: chInfo.displayColor ?? ifd.displayColor,
          channelInfo: chInfo,
        ),
      };

      slide.levels.add(LeicaSlideLevel(
        levelIndex: slide.levels.length,
        width: w,
        height: h,
        tileWidth: tileW,
        tileHeight: tileH,
        channels: levelChannels,
      ));
    }
  } else {
    // Fluorescence
    final allDims = <LeicaScnDimension>[];
    for (final img in primaryViewGroup) {
      allDims.addAll(img.dimensions);
    }
    final rSet = allDims.map((d) => d.r).toSet().toList()..sort();
    final bool useExplicitR = rSet.length > 1;
    final int levelCount = useExplicitR
        ? rSet.length
        : (primaryViewGroup.isNotEmpty
            ? primaryViewGroup.map((img) => img.dimensions.where((d) => d.z == 0).length).reduce(math.max)
            : 0);

    for (var lvlIdx = 0; lvlIdx < levelCount; lvlIdx++) {
      final r = useExplicitR ? rSet[lvlIdx] : null;
      final levelChannels = <int, LeicaChannelRaster>{};
      int levelWidth = 0;
      int levelHeight = 0;
      int tileW = 512;
      int tileH = 512;

      for (var chIdx = 0; chIdx < channels.length; chIdx++) {
        LeicaScnDimension? dim;
        if (useExplicitR) {
          if (primaryViewGroup.length > 1) {
            if (chIdx < primaryViewGroup.length) {
              dim = primaryViewGroup[chIdx].dimensions.where((d) => d.r == r && d.z == 0).firstOrNull;
            }
          } else if (distinctC.length > 1) {
            final cVal = distinctC[chIdx];
            dim = primaryViewGroup.first.dimensions.where((d) => d.r == r && d.c == cVal && d.z == 0).firstOrNull;
          } else {
            dim = primaryViewGroup.first.dimensions.where((d) => d.r == r && d.z == 0).firstOrNull;
          }
        } else {
          // Rank by descending sizeX
          List<LeicaScnDimension> chDims;
          if (primaryViewGroup.length > 1) {
            chDims = chIdx < primaryViewGroup.length
                ? (primaryViewGroup[chIdx].dimensions.where((d) => d.z == 0).toList()..sort((a, b) => b.sizeX.compareTo(a.sizeX)))
                : [];
          } else if (distinctC.length > 1) {
            final cVal = distinctC[chIdx];
            chDims = primaryViewGroup.first.dimensions.where((d) => d.c == cVal && d.z == 0).toList()..sort((a, b) => b.sizeX.compareTo(a.sizeX));
          } else {
            chDims = primaryViewGroup.first.dimensions.where((d) => d.z == 0).toList()..sort((a, b) => b.sizeX.compareTo(a.sizeX));
          }
          if (lvlIdx < chDims.length) {
            dim = chDims[lvlIdx];
          }
        }

        if (dim == null) continue;

        LeicaIfdData? ifd;
        int? resolvedOffset;

        if (dim.ifd < ifdOffsets.length) {
          final candOffset = ifdOffsets[dim.ifd];
          final candIfd = ifdPool[candOffset] ?? await readLeicaIfdData(raf, candOffset, endian, isBigTiff, globalJpegTables);
          if (candIfd != null) {
            ifdPool[candOffset] = candIfd;
            if (candIfd.width == dim.sizeX && candIfd.height == dim.sizeY) {
              ifd = candIfd;
              resolvedOffset = candOffset;
            }
          }
        }

        if (ifd == null) {
          discoveredIfds ??= await _discoverAllTiffIfds(raf, endian, isBigTiff, globalJpegTables);
          ifdPool.addAll(discoveredIfds);
          for (final entry in discoveredIfds.entries) {
            if (entry.value.width == dim.sizeX && entry.value.height == dim.sizeY) {
              ifd = entry.value;
              resolvedOffset = entry.key;
              break;
            }
          }
        }

        if (ifd == null || resolvedOffset == null) continue;

        final w = dim.sizeX > 0 ? dim.sizeX : ifd.width;
        final h = dim.sizeY > 0 ? dim.sizeY : ifd.height;
        if (w > levelWidth) levelWidth = w;
        if (h > levelHeight) levelHeight = h;
        if (ifd.tileWidth != null && ifd.tileWidth! > 0) tileW = ifd.tileWidth!;
        if (ifd.tileHeight != null && ifd.tileHeight! > 0) tileH = ifd.tileHeight!;

        final chInfo = channels[chIdx];
        levelChannels[chIdx] = LeicaChannelRaster(
          ifdOffset: resolvedOffset,
          width: w,
          height: h,
          tileWidth: tileW,
          tileHeight: tileH,
          compression: ifd.compression,
          samplesPerPixel: ifd.samplesPerPixel,
          predictor: ifd.predictor,
          photometricInterpretation: ifd.photometricInterpretation,
          tileOffsets: ifd.tileOffsets,
          tileByteCounts: ifd.tileByteCounts,
          jpegTables: ifd.jpegTables,
          iccProfile: ifd.iccProfile,
          colorMap: ifd.colorMap,
          displayColor: chInfo.displayColor ?? ifd.displayColor,
          channelInfo: chInfo,
        );
      }

      if (levelChannels.isNotEmpty && levelWidth > 0 && levelHeight > 0) {
        slide.levels.add(LeicaSlideLevel(
          levelIndex: slide.levels.length,
          width: levelWidth,
          height: levelHeight,
          tileWidth: tileW,
          tileHeight: tileH,
          channels: levelChannels,
        ));
      }
    }
  }

  // Ensure levels are sorted from highest resolution to lowest resolution
  slide.levels.sort((a, b) => b.width.compareTo(a.width));
  for (var i = 0; i < slide.levels.length; i++) {
    slide.levels[i] = LeicaSlideLevel(
      levelIndex: i,
      width: slide.levels[i].width,
      height: slide.levels[i].height,
      tileWidth: slide.levels[i].tileWidth,
      tileHeight: slide.levels[i].tileHeight,
      channels: slide.levels[i].channels,
    );
  }

  // 6. Build Associations
  // 6a. Macro image
  LeicaAssociatedRaster? macroRaster;
  if (macroImages.isNotEmpty) {
    final macroImg = macroImages.first;
    final dim = macroImg.dimensions.firstOrNull;
    if (dim != null) {
      LeicaIfdData? ifd;
      int? offset;
      if (dim.ifd < ifdOffsets.length) {
        final candOffset = ifdOffsets[dim.ifd];
        final candIfd = ifdPool[candOffset] ?? await readLeicaIfdData(raf, candOffset, endian, isBigTiff, globalJpegTables);
        if (candIfd != null) {
          ifdPool[candOffset] = candIfd;
          if (candIfd.width == dim.sizeX && candIfd.height == dim.sizeY) {
            ifd = candIfd;
            offset = candOffset;
          }
        }
      }
      if (ifd == null) {
        discoveredIfds ??= await _discoverAllTiffIfds(raf, endian, isBigTiff, globalJpegTables);
        ifdPool.addAll(discoveredIfds);
        for (final entry in discoveredIfds.entries) {
          if (entry.value.width == dim.sizeX && entry.value.height == dim.sizeY) {
            ifd = entry.value;
            offset = entry.key;
            break;
          }
        }
      }
      if (ifd != null && offset != null) {
        macroRaster = LeicaAssociatedRaster(
          type: 'macro',
          ifdOffset: offset,
          width: dim.sizeX > 0 ? dim.sizeX : ifd.width,
          height: dim.sizeY > 0 ? dim.sizeY : ifd.height,
          tileWidth: ifd.tileWidth,
          tileHeight: ifd.tileHeight,
          compression: ifd.compression,
          samplesPerPixel: ifd.samplesPerPixel,
          predictor: ifd.predictor,
          photometricInterpretation: ifd.photometricInterpretation,
          isTiled: ifd.isTiled,
          tileOffsets: ifd.tileOffsets,
          tileByteCounts: ifd.tileByteCounts,
          stripOffsets: ifd.stripOffsets,
          stripByteCounts: ifd.stripByteCounts,
          rowsPerStrip: ifd.rowsPerStrip,
          jpegTables: ifd.jpegTables,
          colorMap: ifd.colorMap,
          displayColor: ifd.displayColor,
        );
      }
    }
  }

  // Check supplementalImages for macro
  for (final supp in collection.supplementalImages) {
    if (supp.type.toLowerCase() == 'macro' && macroRaster == null) {
      final offset = supp.ifd < ifdOffsets.length ? ifdOffsets[supp.ifd] : supp.ifd;
      final ifd = ifdPool[offset] ?? await readLeicaIfdData(raf, offset, endian, isBigTiff, globalJpegTables);
      if (ifd != null) {
        macroRaster = LeicaAssociatedRaster(
          type: 'macro',
          ifdOffset: offset,
          width: ifd.width,
          height: ifd.height,
          tileWidth: ifd.tileWidth,
          tileHeight: ifd.tileHeight,
          compression: ifd.compression,
          samplesPerPixel: ifd.samplesPerPixel,
          predictor: ifd.predictor,
          photometricInterpretation: ifd.photometricInterpretation,
          isTiled: ifd.isTiled,
          tileOffsets: ifd.tileOffsets,
          tileByteCounts: ifd.tileByteCounts,
          stripOffsets: ifd.stripOffsets,
          stripByteCounts: ifd.stripByteCounts,
          rowsPerStrip: ifd.rowsPerStrip,
          jpegTables: ifd.jpegTables,
          colorMap: ifd.colorMap,
          displayColor: ifd.displayColor,
        );
      }
    }
  }

  if (macroRaster != null) {
    slide.associations['macro'] = macroRaster;
  }

  // 6b. Other supplemental images (label, barcode, thumbnail)
  for (final supp in collection.supplementalImages) {
    final t = supp.type.toLowerCase();
    if (t == 'macro') continue;
    final offset = supp.ifd < ifdOffsets.length ? ifdOffsets[supp.ifd] : supp.ifd;
    final ifd = ifdPool[offset] ?? await readLeicaIfdData(raf, offset, endian, isBigTiff, globalJpegTables);
    if (ifd != null) {
      slide.associations[t] = LeicaAssociatedRaster(
        type: t,
        ifdOffset: offset,
        width: ifd.width,
        height: ifd.height,
        tileWidth: ifd.tileWidth,
        tileHeight: ifd.tileHeight,
        compression: ifd.compression,
        samplesPerPixel: ifd.samplesPerPixel,
        predictor: ifd.predictor,
        photometricInterpretation: ifd.photometricInterpretation,
        isTiled: ifd.isTiled,
        tileOffsets: ifd.tileOffsets,
        tileByteCounts: ifd.tileByteCounts,
        stripOffsets: ifd.stripOffsets,
        stripByteCounts: ifd.stripByteCounts,
        rowsPerStrip: ifd.rowsPerStrip,
        jpegTables: ifd.jpegTables,
        colorMap: ifd.colorMap,
        displayColor: ifd.displayColor,
      );
    }
  }

  // Configure initial channel / composite settings
  if (activeChannel != null) {
    slide.selectChannel(activeChannel);
  }
  if (compositeChannels != null && compositeChannels.isNotEmpty) {
    slide.setCompositeChannels(compositeChannels);
  }
  if (windowCenter != null || windowWidth != null || autoWindowLevel) {
    slide.setWindowLevel(center: windowCenter, width: windowWidth, auto: autoWindowLevel);
  }

  return slide;
}

// ---------------------------------------------------------------------------
// Low-level TIFF IFD reader primitives
// ---------------------------------------------------------------------------

class _LeicaIfdHeader {
  final int numEntries;
  final int nextIfdOffsetPos;

  const _LeicaIfdHeader({
    required this.numEntries,
    required this.nextIfdOffsetPos,
  });
}

class _LeicaIfdEntry {
  final int tag;
  final int dataType;
  final int count;
  final int valueOffset;
  final ByteData entryBd;
  final int offsetInEntry;
  final int inlineMaxBytes;

  const _LeicaIfdEntry({
    required this.tag,
    required this.dataType,
    required this.count,
    required this.valueOffset,
    required this.entryBd,
    required this.offsetInEntry,
    required this.inlineMaxBytes,
  });
}

Future<_LeicaIfdHeader?> _readLeicaIfdHeader(
  RandomAccessFile raf,
  int ifdOffset,
  Endian endian,
  bool isBigTiff,
) async {
  if (ifdOffset <= 0) return null;
  final fileLen = await raf.length();
  final minHeaderLen = isBigTiff ? 8 : 2;
  if (ifdOffset + minHeaderLen > fileLen) return null;

  await raf.setPosition(ifdOffset);
  if (isBigTiff) {
    final countBytes = await raf.read(8);
    if (countBytes.length < 8) return null;
    final numEntries = ByteData.sublistView(countBytes).getUint64(0, endian);
    if (numEntries <= 0 || numEntries > 65535) return null;
    final nextIfdOffsetPos = ifdOffset + 8 + numEntries * 20;
    if (nextIfdOffsetPos < 0 || nextIfdOffsetPos + 8 > fileLen) return null;
    return _LeicaIfdHeader(
      numEntries: numEntries,
      nextIfdOffsetPos: nextIfdOffsetPos,
    );
  } else {
    final countBytes = await raf.read(2);
    if (countBytes.length < 2) return null;
    final numEntries = ByteData.sublistView(countBytes).getUint16(0, endian);
    if (numEntries <= 0) return null;
    final nextIfdOffsetPos = ifdOffset + 2 + numEntries * 12;
    if (nextIfdOffsetPos < 0 || nextIfdOffsetPos + 4 > fileLen) return null;
    return _LeicaIfdHeader(
      numEntries: numEntries,
      nextIfdOffsetPos: nextIfdOffsetPos,
    );
  }
}

Future<_LeicaIfdEntry?> _readLeicaIfdEntry(
  RandomAccessFile raf,
  Endian endian,
  bool isBigTiff,
) async {
  if (isBigTiff) {
    final entryBytes = await raf.read(20);
    if (entryBytes.length < 20) return null;
    final entryBd = ByteData.sublistView(entryBytes);
    final tag = entryBd.getUint16(0, endian);
    final dataType = entryBd.getUint16(2, endian);
    final count = entryBd.getUint64(4, endian);
    final valueOffset = entryBd.getUint64(12, endian);
    return _LeicaIfdEntry(
      tag: tag,
      dataType: dataType,
      count: count,
      valueOffset: valueOffset,
      entryBd: entryBd,
      offsetInEntry: 12,
      inlineMaxBytes: 8,
    );
  } else {
    final entryBytes = await raf.read(12);
    if (entryBytes.length < 12) return null;
    final entryBd = ByteData.sublistView(entryBytes);
    final tag = entryBd.getUint16(0, endian);
    final dataType = entryBd.getUint16(2, endian);
    final count = entryBd.getUint32(4, endian);
    final valueOffset = entryBd.getUint32(8, endian);
    return _LeicaIfdEntry(
      tag: tag,
      dataType: dataType,
      count: count,
      valueOffset: valueOffset,
      entryBd: entryBd,
      offsetInEntry: 8,
      inlineMaxBytes: 4,
    );
  }
}

Future<int> _readLeicaNextIfdOffset(
  RandomAccessFile raf,
  int nextIfdOffsetPos,
  Endian endian,
  bool isBigTiff,
) async {
  final fileLen = await raf.length();
  if (nextIfdOffsetPos + (isBigTiff ? 8 : 4) > fileLen) return 0;
  await raf.setPosition(nextIfdOffsetPos);
  if (isBigTiff) {
    final bytes = await raf.read(8);
    if (bytes.length < 8) return 0;
    return ByteData.sublistView(bytes).getUint64(0, endian);
  } else {
    final bytes = await raf.read(4);
    if (bytes.length < 4) return 0;
    return ByteData.sublistView(bytes).getUint32(0, endian);
  }
}

int _readLeicaTiffValue(
  int type,
  int count,
  int valueOffset,
  ByteData entryBd,
  int offsetInEntry,
  Endian endian,
) {
  if (type == 1) return entryBd.getUint8(offsetInEntry);
  if (type == 3) return entryBd.getUint16(offsetInEntry, endian);
  if (type == 4) return entryBd.getUint32(offsetInEntry, endian);
  if (type == 16 || type == 18) return entryBd.getUint64(offsetInEntry, endian);
  if (type == 6) return entryBd.getInt8(offsetInEntry);
  if (type == 8) return entryBd.getInt16(offsetInEntry, endian);
  if (type == 9) return entryBd.getInt32(offsetInEntry, endian);
  if (type == 17) return entryBd.getInt64(offsetInEntry, endian);
  return valueOffset;
}

Future<String?> _readLeicaTiffString(
  RandomAccessFile raf,
  int count,
  int valueOffset, {
  int inlineMaxBytes = 4,
  ByteData? entryBd,
  int offsetInEntry = 8,
}) async {
  if (count <= 0) return null;
  Uint8List descBytes;
  if (count <= inlineMaxBytes && entryBd != null) {
    descBytes = entryBd.buffer.asUint8List(
      entryBd.offsetInBytes + offsetInEntry,
      count,
    );
  } else {
    final currentPos = await raf.position();
    await raf.setPosition(valueOffset);
    descBytes = await raf.read(count);
    await raf.setPosition(currentPos);
  }
  var len = descBytes.length;
  while (len > 0 && descBytes[len - 1] == 0) {
    len--;
  }
  return utf8.decode(descBytes.sublist(0, len), allowMalformed: true).trim();
}

Future<List<int>> _readLeicaTiffArray(
  RandomAccessFile raf,
  int type,
  int count,
  int valueOffset,
  Endian endian, {
  int inlineMaxBytes = 4,
  ByteData? entryBd,
  int offsetInEntry = 8,
}) async {
  if (count <= 0) return const [];

  int elementSize = 0;
  if (type == 1 || type == 6 || type == 7) {
    elementSize = 1;
  } else if (type == 3 || type == 8) {
    elementSize = 2;
  } else if (type == 4 || type == 9 || type == 11) {
    elementSize = 4;
  } else if (type == 16 || type == 17 || type == 18 || type == 5 || type == 10 || type == 12) {
    elementSize = 8;
  } else {
    elementSize = 4;
  }

  final totalBytes = count * elementSize;
  ByteData bd;
  int baseOffset = 0;

  if (totalBytes <= inlineMaxBytes && entryBd != null) {
    bd = entryBd;
    baseOffset = offsetInEntry;
  } else {
    final currentPos = await raf.position();
    await raf.setPosition(valueOffset);
    final bytes = await raf.read(totalBytes);
    await raf.setPosition(currentPos);
    if (bytes.length < totalBytes) return const [];
    bd = ByteData.sublistView(bytes);
  }

  final result = List<int>.filled(count, 0);
  for (var i = 0; i < count; i++) {
    final off = baseOffset + i * elementSize;
    if (type == 1) {
      result[i] = bd.getUint8(off);
    } else if (type == 3) {
      result[i] = bd.getUint16(off, endian);
    } else if (type == 4) {
      result[i] = bd.getUint32(off, endian);
    } else if (type == 16 || type == 18) {
      result[i] = bd.getUint64(off, endian);
    } else if (type == 8) {
      result[i] = bd.getInt16(off, endian);
    } else if (type == 9) {
      result[i] = bd.getInt32(off, endian);
    } else if (type == 17) {
      result[i] = bd.getInt64(off, endian);
    } else if (type == 6) {
      result[i] = bd.getInt8(off);
    } else {
      result[i] = bd.getUint32(off, endian);
    }
  }
  return result;
}
