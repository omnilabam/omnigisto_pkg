import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import '../../types/types.dart';
import 'dicom.dart';

/// Configuration for a single channel in a pseudo-colored RGB composite (e.g. DAPI + 2-3 markers).
class DicomChannelBlend {
  /// 0-based channel index to sample (if [channelName] is not used).
  final int? channelIndex;

  /// Channel name or optical path ID to sample (e.g. 'DAPI', 'CD3', 'CD8', 'Pan-CK').
  final String? channelName;

  /// Pseudo-color in 0xRRGGBB format (e.g. 0x0000FF for Blue/DAPI, 0x00FF00 for Green, 0xFF0000 for Red).
  final int color;

  /// Relative intensity weight / gain (default 1.0).
  final double weight;

  /// Optional Window Center override for this channel.
  final double? windowCenter;

  /// Optional Window Width override for this channel.
  final double? windowWidth;

  /// If `true`, automatically computes Window Center / Window Width from tile min/max when not set.
  final bool? autoWindow;

  const DicomChannelBlend({
    this.channelIndex,
    this.channelName,
    required this.color,
    this.weight = 1.0,
    this.windowCenter,
    this.windowWidth,
    this.autoWindow,
  });

  /// Standard fluorescence pseudo-colors (0xRRGGBB).
  static const int blueDapi = 0x0000FF;
  static const int green = 0x00FF00;
  static const int red = 0xFF0000;
  static const int cyan = 0x00FFFF;
  static const int magenta = 0xFF00FF;
  static const int yellow = 0xFFFF00;
  static const int orange = 0xFF8000;
  static const int white = 0xFFFFFF;

  /// Default color palette for markers paired with Blue DAPI.
  static const List<int> defaultMarkerPalette = [
    green,
    red,
    cyan,
    magenta,
    yellow,
    orange,
  ];

  @override
  String toString() =>
      'DicomChannelBlend(channel: ${channelName ?? channelIndex}, '
      'color: 0x${color.toRadixString(16).padLeft(6, '0')}, weight: $weight)';
}

class _ChannelSlicePlane {
  final int channelIndex;
  final int sliceIndex;
  final int tilesAcross;
  final int tilesDown;
  final List<DicomFile> sources;
  final Int32List tileSourceIndex;
  final Int32List tileFrameIndex;

  _ChannelSlicePlane({
    required this.channelIndex,
    required this.sliceIndex,
    required this.tilesAcross,
    required this.tilesDown,
    required this.sources,
    required this.tileSourceIndex,
    required this.tileFrameIndex,
  });
}

/// Represents a single resolution layer or associated raster from a DICOM WSI series.
///
/// For HTAN / Multiplexed WSI datasets, all channels (`OpticalPathSequence` / `Channel`)
/// and focal planes (`SliceProgressiveIndex`) sharing the same matrix dimensions
/// (`TotalPixelMatrixColumns` x `TotalPixelMatrixRows`) are grouped into a single [DicomRaster].
class DicomRaster {
  final DicomFile dicom;
  final DicomMetadata metadata;
  final int width;
  final int height;
  final int tileWidth;
  final int tileHeight;
  final int numberOfFrames;
  final int tilesAcross;
  final int tilesDown;
  final Map<String, String> properties;
  final Int32List? tileToFrame;
  final List<DicomChannelInfo> channels;
  final int sliceCount;
  final Map<(int, int), _ChannelSlicePlane> _planes;

  /// Reference to parent slide for inheriting active channel / composite / window settings.
  DicomSlideFile? _slide;

  DicomRaster({
    required this.dicom,
    required this.metadata,
    required this.width,
    required this.height,
    required this.tileWidth,
    required this.tileHeight,
    required this.numberOfFrames,
    Map<String, String>? properties,
    Int32List? tileToFrame,
    List<DicomChannelInfo>? channels,
    int? sliceCount,
    Map<(int, int), _ChannelSlicePlane>? planes,
  })  : tilesAcross = tileWidth > 0 ? (width + tileWidth - 1) ~/ tileWidth : 1,
        tilesDown = tileHeight > 0 ? (height + tileHeight - 1) ~/ tileHeight : 1,
        channels = channels ??
            (metadata.opticalPaths.isNotEmpty
                ? List<DicomChannelInfo>.unmodifiable(metadata.opticalPaths)
                : [
                    DicomChannelInfo(
                      index: 0,
                      id: metadata.sharedOpticalPathId ?? '1',
                      name: metadata.seriesDescription ??
                          metadata.contentLabel ??
                          metadata.sharedOpticalPathId ??
                          'Channel 1',
                      windowCenter: metadata.windowCenter,
                      windowWidth: metadata.windowWidth,
                    ),
                  ]),
        sliceCount = sliceCount ??
            (metadata.totalPixelMatrixFocalPlanes > 0
                ? metadata.totalPixelMatrixFocalPlanes
                : 1),
        _planes = planes ?? {},
        tileToFrame = tileToFrame ??
            _buildTileToFrame(
              metadata,
              tileWidth > 0 ? tileWidth : width,
              tileHeight > 0 ? tileHeight : height,
              width,
              height,
              numberOfFrames,
            ),
        properties = properties ??
            _buildProperties(
              metadata,
              channels ?? metadata.opticalPaths,
              sliceCount ?? metadata.totalPixelMatrixFocalPlanes,
            );

  static Map<String, String> _buildProperties(
    DicomMetadata metadata,
    List<DicomChannelInfo> channels,
    int sliceCount,
  ) {
    final props = <String, String>{
      'SOPClassUID': metadata.sopClassUid,
      'SOPInstanceUID': metadata.sopInstanceUid,
      'StudyInstanceUID': metadata.studyInstanceUid,
      'SeriesInstanceUID': metadata.seriesInstanceUid,
      'TransferSyntax': metadata.transferSyntax,
      'BitsAllocated': '${metadata.bitsAllocated}',
      'BitsStored': '${metadata.bitsStored}',
      'SamplesPerPixel': '${metadata.samplesPerPixel}',
      'PhotometricInterpretation': metadata.photometricInterpretation,
      'ChannelCount': '${channels.isEmpty ? 1 : channels.length}',
      'SliceCount': '${sliceCount < 1 ? 1 : sliceCount}',
    };
    if (channels.isNotEmpty) {
      props['Channels'] = channels.map((c) => c.name).join(',');
      props['ChannelIds'] = channels.map((c) => c.id).join(',');
    }
    if (metadata.windowCenter != null) {
      props['WindowCenter'] = '${metadata.windowCenter}';
    }
    if (metadata.windowWidth != null) {
      props['WindowWidth'] = '${metadata.windowWidth}';
    }
    return props;
  }

  /// Builds a grouped [DicomRaster] from one or more DICOM instances sharing the same
  /// matrix resolution (`TotalPixelMatrixColumns` x `TotalPixelMatrixRows`).
  factory DicomRaster.fromInstances(
    List<({DicomFile dicom, DicomMetadata meta})> instances, {
    required int width,
    required int height,
  }) {
    final first = instances.first;
    final tileW =
        first.meta.columns > 0 ? first.meta.columns : width;
    final tileH =
        first.meta.rows > 0 ? first.meta.rows : height;
    final across = tileW > 0 ? (width + tileW - 1) ~/ tileW : 1;
    final down = tileH > 0 ? (height + tileH - 1) ~/ tileH : 1;
    final tilesPerPlane = math.max(1, across * down);

    final channelList = <DicomChannelInfo>[];
    final channelKeyToIndex = <String, int>{};
    final planes = <(int, int), _ChannelSlicePlane>{};
    var maxSliceIndex = 0;
    var totalFrames = 0;

    int ensureChannel({
      required String key,
      required String id,
      required String name,
      String? description,
      int? displayColor,
      double? wavelength,
      double? windowCenter,
      double? windowWidth,
    }) {
      final existing = channelKeyToIndex[key];
      if (existing != null) return existing;
      final idx = channelList.length;
      channelKeyToIndex[key] = idx;
      channelList.add(
        DicomChannelInfo(
          index: idx,
          id: id,
          name: name,
          description: description,
          displayColor: displayColor,
          illuminationWaveLength: wavelength,
          windowCenter: windowCenter,
          windowWidth: windowWidth,
        ),
      );
      return idx;
    }

    _ChannelSlicePlane getOrCreatePlane(int chIdx, int slIdx) {
      if (slIdx > maxSliceIndex) maxSliceIndex = slIdx;
      return planes.putIfAbsent(
        (chIdx, slIdx),
        () => _ChannelSlicePlane(
          channelIndex: chIdx,
          sliceIndex: slIdx,
          tilesAcross: across,
          tilesDown: down,
          sources: <DicomFile>[],
          tileSourceIndex: Int32List(tilesPerPlane)..fillRange(0, tilesPerPlane, -1),
          tileFrameIndex: Int32List(tilesPerPlane)..fillRange(0, tilesPerPlane, -1),
        ),
      );
    }

    // Sort instances deterministically before indexing channels/slices.
    final sortedInstances = List<({DicomFile dicom, DicomMetadata meta})>.from(instances);
    sortedInstances.sort(_compareInstances);

    for (var instIdx = 0; instIdx < sortedInstances.length; instIdx++) {
      final item = sortedInstances[instIdx];
      final dicom = item.dicom;
      final meta = item.meta;
      final numFrames = meta.numberOfFrames > 0 ? meta.numberOfFrames : 1;
      totalFrames += numFrames;

      // Seed opticalPaths from instance metadata if defined.
      final localOptMap = <String, DicomChannelInfo>{};
      for (final op in meta.opticalPaths) {
        localOptMap[op.id] = op;
      }

      // Locate dimension pointers in DimensionIndexSequence (0020,9222).
      var colDimIdx = -1;
      var rowDimIdx = -1;
      var channelDimIdx = -1;
      var sliceDimIdx = -1;
      for (var d = 0; d < meta.dimensionIndices.length; d++) {
        final dim = meta.dimensionIndices[d];
        if (colDimIdx == -1 && dim.isColumn) {
          colDimIdx = d;
        } else if (rowDimIdx == -1 && dim.isRow) {
          rowDimIdx = d;
        } else if (channelDimIdx == -1 && dim.isChannel) {
          channelDimIdx = d;
        } else if (sliceDimIdx == -1 && dim.isSlice) {
          sliceDimIdx = d;
        }
      }

      // Collect distinct Z offsets for progressive slice indexing if present.
      final zValues = <double>{};
      if (meta.sharedZOffset != null) zValues.add(meta.sharedZOffset!);
      if (meta.perFrameDescriptors != null) {
        for (final d in meta.perFrameDescriptors!) {
          if (d.zOffset != null) zValues.add(d.zOffset!);
        }
      }
      final sortedZ = zValues.toList()..sort();

      // Determine instance-level default channel identity.
      final instOptId = meta.sharedOpticalPathId ??
          (meta.opticalPaths.length == 1 ? meta.opticalPaths.first.id : null);
      final instOptInfo = instOptId != null ? localOptMap[instOptId] : null;
      final instLabel = instOptInfo?.name ??
          meta.seriesDescription ??
          meta.contentLabel ??
          instOptId;

      int? instanceFallbackChannelIdx;

      for (var f = 0; f < numFrames; f++) {
        final desc = (meta.perFrameDescriptors != null &&
                f < meta.perFrameDescriptors!.length)
            ? meta.perFrameDescriptors![f]
            : null;
        final pos = (meta.perFramePositions != null &&
                f < meta.perFramePositions!.length)
            ? meta.perFramePositions![f]
            : null;
        final dimVals = desc?.dimensionIndexValues;

        // 1. Resolve tile (tx, ty)
        int tx;
        int ty;
        if (desc?.colPos != null && desc?.rowPos != null) {
          tx = (desc!.colPos! - 1) ~/ tileW;
          ty = (desc.rowPos! - 1) ~/ tileH;
        } else if (pos != null) {
          tx = (pos.colPos - 1) ~/ tileW;
          ty = (pos.rowPos - 1) ~/ tileH;
        } else if (dimVals != null &&
            (colDimIdx >= 0 && colDimIdx < dimVals.length ||
                rowDimIdx >= 0 && rowDimIdx < dimVals.length)) {
          final rawC =
              (colDimIdx >= 0 && colDimIdx < dimVals.length) ? dimVals[colDimIdx] : 1;
          final rawR =
              (rowDimIdx >= 0 && rowDimIdx < dimVals.length) ? dimVals[rowDimIdx] : 1;
          tx = rawC > across ? (rawC - 1) ~/ tileW : math.max(0, rawC - 1);
          ty = rawR > down ? (rawR - 1) ~/ tileH : math.max(0, rawR - 1);
        } else {
          final frameWithConcat = f + (meta.concatenationFrameOffsetNumber ?? 0);
          final localTile = frameWithConcat % tilesPerPlane;
          tx = localTile % across;
          ty = localTile ~/ across;
        }

        if (tx < 0 || tx >= across || ty < 0 || ty >= down) continue;
        final tileFlatIdx = ty * across + tx;

        // 2. Resolve slice index (SliceProgressiveIndex)
        var slIdx = 0;
        if (dimVals != null && sliceDimIdx >= 0 && sliceDimIdx < dimVals.length) {
          slIdx = math.max(0, dimVals[sliceDimIdx] - 1);
        } else if (sliceDimIdx >= 0 && desc?.inStackPositionNumber != null) {
          slIdx = math.max(0, desc!.inStackPositionNumber! - 1);
        } else if (channelDimIdx >= 0 && desc?.inStackPositionNumber != null) {
          slIdx = math.max(0, desc!.inStackPositionNumber! - 1);
        } else if (desc?.zOffset != null && sortedZ.length > 1) {
          final zIdx = sortedZ.indexOf(desc!.zOffset!);
          if (zIdx >= 0) slIdx = zIdx;
        } else if (meta.totalPixelMatrixFocalPlanes > 1 &&
            numFrames >= tilesPerPlane * meta.totalPixelMatrixFocalPlanes) {
          final planeIdx = f ~/ tilesPerPlane;
          slIdx = planeIdx % meta.totalPixelMatrixFocalPlanes;
        }

        // 3. Resolve channel / optical path
        String? frameOptId = desc?.opticalPathId;
        DicomChannelInfo? optInfo =
            frameOptId != null ? localOptMap[frameOptId] : null;

        if (frameOptId == null &&
            dimVals != null &&
            channelDimIdx >= 0 &&
            channelDimIdx < dimVals.length) {
          final chVal = dimVals[channelDimIdx];
          final zeroBased = math.max(0, chVal - 1);
          if (zeroBased < meta.opticalPaths.length) {
            optInfo = meta.opticalPaths[zeroBased];
            frameOptId = optInfo.id;
          } else {
            frameOptId = '$chVal';
          }
        }

        if (frameOptId == null &&
            channelDimIdx == -1 &&
            sliceDimIdx == -1 &&
            desc?.inStackPositionNumber != null &&
            desc!.inStackPositionNumber! > 0) {
          final chVal = desc.inStackPositionNumber!;
          final zeroBased = chVal - 1;
          if (zeroBased < meta.opticalPaths.length) {
            optInfo = meta.opticalPaths[zeroBased];
            frameOptId = optInfo.id;
          } else {
            frameOptId = '$chVal';
          }
        }

        if (frameOptId == null &&
            meta.opticalPaths.length > 1 &&
            numFrames > tilesPerPlane) {
          final focalPlanes = meta.totalPixelMatrixFocalPlanes > 0
              ? meta.totalPixelMatrixFocalPlanes
              : 1;
          final planeIdx = f ~/ tilesPerPlane;
          final chOrd =
              (planeIdx ~/ focalPlanes).clamp(0, meta.opticalPaths.length - 1);
          optInfo = meta.opticalPaths[chOrd];
          frameOptId = optInfo.id;
        }

        int chIdx;
        if (frameOptId != null && frameOptId.isNotEmpty) {
          final name = optInfo?.name ??
              ((instLabel != null &&
                      instLabel.isNotEmpty &&
                      meta.opticalPaths.length <= 1)
                  ? instLabel
                  : 'Channel $frameOptId');
          chIdx = ensureChannel(
            key: 'id:$frameOptId',
            id: frameOptId,
            name: name,
            description: optInfo?.description,
            displayColor: optInfo?.displayColor,
            wavelength: optInfo?.illuminationWaveLength,
            windowCenter: desc?.windowCenter ??
                optInfo?.windowCenter ??
                meta.windowCenter,
            windowWidth:
                desc?.windowWidth ?? optInfo?.windowWidth ?? meta.windowWidth,
          );
        } else if (instOptId != null && instOptId.isNotEmpty) {
          final candidateKey = 'id:$instOptId';
          final existingCh = channelKeyToIndex[candidateKey];
          if (existingCh != null && f == 0 && instanceFallbackChannelIdx == null) {
            final existingPlane = planes[(existingCh, slIdx)];
            final isCollision = existingPlane != null &&
                existingPlane.tileFrameIndex[tileFlatIdx] != -1 &&
                (meta.inConcatenationNumber ?? 1) <= 1 &&
                (meta.concatenationFrameOffsetNumber ?? 0) == 0;
            if (isCollision) {
              final nextNum = channelList.length + 1;
              final label = instLabel != null && instLabel != instOptId
                  ? instLabel
                  : 'Channel $nextNum';
              instanceFallbackChannelIdx = ensureChannel(
                key: 'inst:$instIdx',
                id: '$nextNum',
                name: label,
                description: instOptInfo?.description,
                displayColor: instOptInfo?.displayColor,
                wavelength: instOptInfo?.illuminationWaveLength,
                windowCenter: meta.windowCenter,
                windowWidth: meta.windowWidth,
              );
            } else {
              instanceFallbackChannelIdx = existingCh;
            }
          }
          chIdx = instanceFallbackChannelIdx ??
              ensureChannel(
                key: candidateKey,
                id: instOptId,
                name: instLabel ?? 'Channel $instOptId',
                description: instOptInfo?.description,
                displayColor: instOptInfo?.displayColor,
                wavelength: instOptInfo?.illuminationWaveLength,
                windowCenter:
                    instOptInfo?.windowCenter ?? meta.windowCenter,
                windowWidth: instOptInfo?.windowWidth ?? meta.windowWidth,
              );
          instanceFallbackChannelIdx ??= chIdx;
        } else {
          // No explicit OpticalPathIdentifier on frame or instance:
          // Check if multiple planes exist within this file or across files.
          final planeOrdinalInFile =
              (desc?.colPos == null && pos == null) ? (f ~/ tilesPerPlane) : 0;
          if (planeOrdinalInFile > 0) {
            final chNum = planeOrdinalInFile + 1;
            chIdx = ensureChannel(
              key: 'plane:$instIdx:$planeOrdinalInFile',
              id: '$chNum',
              name: 'Channel $chNum',
              windowCenter: desc?.windowCenter ?? meta.windowCenter,
              windowWidth: desc?.windowWidth ?? meta.windowWidth,
            );
          } else {
            final baseKey = instLabel != null && instLabel.isNotEmpty
                ? 'label:$instLabel'
                : 'default:0';
            final existingCh = channelKeyToIndex[baseKey];
            if (existingCh != null && f == 0 && instanceFallbackChannelIdx == null) {
              final existingPlane = planes[(existingCh, slIdx)];
              final isCollision = existingPlane != null &&
                  existingPlane.tileFrameIndex[tileFlatIdx] != -1 &&
                  (meta.inConcatenationNumber ?? 1) <= 1 &&
                  (meta.concatenationFrameOffsetNumber ?? 0) == 0;
              if (isCollision) {
                final nextNum = channelList.length + 1;
                instanceFallbackChannelIdx = ensureChannel(
                  key: 'inst:$instIdx',
                  id: '$nextNum',
                  name: instLabel ?? 'Channel $nextNum',
                  windowCenter: meta.windowCenter,
                  windowWidth: meta.windowWidth,
                );
              } else {
                instanceFallbackChannelIdx = existingCh;
              }
            }
            if (instanceFallbackChannelIdx != null) {
              final curPlane = getOrCreatePlane(instanceFallbackChannelIdx, slIdx);
              if (curPlane.tileFrameIndex[tileFlatIdx] != -1 && f > 0) {
                // Multi-channel single file where colPos/rowPos repeated for next channel
                final nextNum = channelList.length + 1;
                chIdx = ensureChannel(
                  key: 'frameplane:$instIdx:${f ~/ tilesPerPlane}:$f',
                  id: '$nextNum',
                  name: 'Channel $nextNum',
                  windowCenter: desc?.windowCenter ?? meta.windowCenter,
                  windowWidth: desc?.windowWidth ?? meta.windowWidth,
                );
                instanceFallbackChannelIdx = chIdx;
              } else {
                chIdx = instanceFallbackChannelIdx;
              }
            } else {
              final nextNum = channelList.length + 1;
              chIdx = ensureChannel(
                key: baseKey,
                id: '$nextNum',
                name: instLabel ?? 'Channel $nextNum',
                windowCenter: meta.windowCenter,
                windowWidth: meta.windowWidth,
              );
              instanceFallbackChannelIdx = chIdx;
            }
          }
        }

        final plane = getOrCreatePlane(chIdx, slIdx);
        var srcIdx = plane.sources.indexOf(dicom);
        if (srcIdx < 0) {
          srcIdx = plane.sources.length;
          plane.sources.add(dicom);
        }
        plane.tileSourceIndex[tileFlatIdx] = srcIdx;
        plane.tileFrameIndex[tileFlatIdx] = f;
      }
    }

    if (channelList.isEmpty) {
      channelList.add(
        DicomChannelInfo(
          index: 0,
          id: first.meta.sharedOpticalPathId ?? '1',
          name: first.meta.seriesDescription ??
              first.meta.contentLabel ??
              'Channel 1',
          windowCenter: first.meta.windowCenter,
          windowWidth: first.meta.windowWidth,
        ),
      );
    }

    final primaryPlane = planes[(0, 0)];
    final computedSliceCount = math.max(
      maxSliceIndex + 1,
      first.meta.totalPixelMatrixFocalPlanes,
    );

    return DicomRaster(
      dicom: first.dicom,
      metadata: first.meta,
      width: width,
      height: height,
      tileWidth: tileW,
      tileHeight: tileH,
      numberOfFrames: totalFrames > 0 ? totalFrames : 1,
      channels: List<DicomChannelInfo>.unmodifiable(channelList),
      sliceCount: computedSliceCount,
      planes: planes,
      tileToFrame: primaryPlane?.tileFrameIndex,
    );
  }

  static int _compareInstances(
    ({DicomFile dicom, DicomMetadata meta}) a,
    ({DicomFile dicom, DicomMetadata meta}) b,
  ) {
    final optA = a.meta.sharedOpticalPathId ??
        (a.meta.opticalPaths.length == 1 ? a.meta.opticalPaths.first.id : null);
    final optB = b.meta.sharedOpticalPathId ??
        (b.meta.opticalPaths.length == 1 ? b.meta.opticalPaths.first.id : null);
    if (optA != null && optB != null && optA != optB) {
      final numA = int.tryParse(optA);
      final numB = int.tryParse(optB);
      if (numA != null && numB != null) return numA.compareTo(numB);
      return _naturalCompare(optA, optB);
    }

    final instA = a.meta.instanceNumber;
    final instB = b.meta.instanceNumber;
    if (instA != null && instB != null && instA != instB) {
      return instA.compareTo(instB);
    }

    final concatA = a.meta.inConcatenationNumber;
    final concatB = b.meta.inConcatenationNumber;
    if (concatA != null && concatB != null && concatA != concatB) {
      return concatA.compareTo(concatB);
    }

    final pathA = a.dicom.filePath ?? '';
    final pathB = b.dicom.filePath ?? '';
    return _naturalCompare(pathA, pathB);
  }

  static int _naturalCompare(String a, String b) {
    final reg = RegExp(r'(\d+)|(\D+)');
    final ma = reg.allMatches(a).map((m) => m.group(0)!).toList();
    final mb = reg.allMatches(b).map((m) => m.group(0)!).toList();
    final len = math.min(ma.length, mb.length);
    for (var i = 0; i < len; i++) {
      final pa = ma[i];
      final pb = mb[i];
      if (pa == pb) continue;
      final na = int.tryParse(pa);
      final nb = int.tryParse(pb);
      if (na != null && nb != null) {
        final cmp = na.compareTo(nb);
        if (cmp != 0) return cmp;
      } else {
        final cmp = pa.compareTo(pb);
        if (cmp != 0) return cmp;
      }
    }
    return ma.length.compareTo(mb.length);
  }

  static Int32List? _buildTileToFrame(
    DicomMetadata metadata,
    int effectiveTileW,
    int effectiveTileH,
    int width,
    int height,
    int numberOfFrames,
  ) {
    final perFrame = metadata.perFramePositions;
    if (perFrame == null || perFrame.isEmpty) return null;
    final across = effectiveTileW > 0 ? (width + effectiveTileW - 1) ~/ effectiveTileW : 1;
    final down = effectiveTileH > 0 ? (height + effectiveTileH - 1) ~/ effectiveTileH : 1;
    if (across <= 0 || down <= 0) return null;

    final total = across * down;
    final map = Int32List(total)..fillRange(0, total, -1);

    for (var f = 0; f < perFrame.length && f < numberOfFrames; f++) {
      final pos = perFrame[f];
      final tx = (pos.colPos - 1) ~/ effectiveTileW;
      final ty = (pos.rowPos - 1) ~/ effectiveTileH;
      if (tx >= 0 && tx < across && ty >= 0 && ty < down) {
        if (map[ty * across + tx] == -1) {
          map[ty * across + tx] = f;
        }
      }
    }
    return map;
  }

  /// Number of channels (markers / optical paths) available at this resolution level.
  int get channelCount => channels.isEmpty ? 1 : channels.length;

  /// Finds a channel by 0-based [int] index, channel `id`, or marker `name` (case-insensitive).
  DicomChannelInfo? findChannel(Object? channelIndexOrName) {
    if (channels.isEmpty) return null;
    if (channelIndexOrName == null) {
      final active = _slide?.activeChannel ?? 0;
      return channels[active.clamp(0, channels.length - 1)];
    }
    if (channelIndexOrName is int) {
      if (channelIndexOrName >= 0 && channelIndexOrName < channels.length) {
        return channels[channelIndexOrName];
      }
      return null;
    }
    final query = channelIndexOrName.toString().trim().toLowerCase();
    if (query.isEmpty) return null;
    for (final c in channels) {
      if (c.name.toLowerCase() == query || c.id.toLowerCase() == query) {
        return c;
      }
    }
    for (final c in channels) {
      if (c.name.toLowerCase().contains(query) ||
          (c.description?.toLowerCase().contains(query) ?? false)) {
        return c;
      }
    }
    final parsedIdx = int.tryParse(query);
    if (parsedIdx != null && parsedIdx >= 0 && parsedIdx < channels.length) {
      return channels[parsedIdx];
    }
    return null;
  }

  int _resolveChannelIndex({int? channel, String? channelName}) {
    if (channel != null) {
      return channel.clamp(0, math.max(0, channels.length - 1));
    }
    if (channelName != null && channelName.trim().isNotEmpty) {
      final found = findChannel(channelName);
      if (found != null) return found.index;
    }
    final slideActive = _slide?.activeChannel ?? 0;
    return slideActive.clamp(0, math.max(0, channels.length - 1));
  }

  int _resolveSliceIndex(int? slice) {
    final s = slice ?? _slide?.activeSlice ?? 0;
    return s.clamp(0, math.max(0, sliceCount - 1));
  }

  bool containsTile(int x, int y) {
    return x >= 0 && x < tilesAcross && y >= 0 && y < tilesDown;
  }

  /// Resolves the backing [DicomFile] and frame index for tile `(x, y)` at [channel] and [slice].
  ({DicomFile dicom, int frameIndex})? frameLocationForTile(
    int x,
    int y, {
    int? channel,
    String? channelName,
    int? slice,
  }) {
    if (!containsTile(x, y)) return null;
    final chIdx = _resolveChannelIndex(channel: channel, channelName: channelName);
    final slIdx = _resolveSliceIndex(slice);
    final flatIdx = y * tilesAcross + x;

    final plane = _planes[(chIdx, slIdx)] ?? _planes[(chIdx, 0)];
    if (plane != null && flatIdx < plane.tileFrameIndex.length) {
      final f = plane.tileFrameIndex[flatIdx];
      final sIdx = plane.tileSourceIndex[flatIdx];
      if (f >= 0 && sIdx >= 0 && sIdx < plane.sources.length) {
        return (dicom: plane.sources[sIdx], frameIndex: f);
      }
      return null;
    }

    final frame = frameIndexForTile(x, y, channel: chIdx, slice: slIdx);
    if (frame < 0 || frame >= numberOfFrames) return null;
    return (dicom: dicom, frameIndex: frame);
  }

  int frameIndexForTile(int x, int y, {int? channel, int? slice}) {
    if (x < 0 || x >= tilesAcross || y < 0 || y >= tilesDown) return -1;
    final chIdx = channel ?? (_slide?.activeChannel ?? 0);
    final slIdx = slice ?? (_slide?.activeSlice ?? 0);
    final flatIdx = y * tilesAcross + x;

    final plane = _planes[(chIdx, slIdx)] ?? _planes[(chIdx, 0)];
    if (plane != null && flatIdx < plane.tileFrameIndex.length) {
      return plane.tileFrameIndex[flatIdx];
    }

    if (tileToFrame != null && chIdx == 0 && slIdx == 0) {
      return flatIdx < tileToFrame!.length ? tileToFrame![flatIdx] : -1;
    }
    final tilesPerPlane = tilesAcross * tilesDown;
    return (chIdx * sliceCount + slIdx) * tilesPerPlane + flatIdx;
  }

  Future<Uint8List?> readTile(
    int x,
    int y, {
    int? channel,
    String? channelName,
    int? slice,
    CancellationToken? cancelToken,
  }) async {
    final loc = frameLocationForTile(
      x,
      y,
      channel: channel,
      channelName: channelName,
      slice: slice,
    );
    if (loc == null) return null;
    return extractDicomFrame(loc.dicom, loc.frameIndex, cancelToken: cancelToken);
  }

  Future<img.Image?> readTileImage(
    int x,
    int y, {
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
    if (!containsTile(x, y) || cancelToken?.isCancelled == true) return null;

    final effectiveComposite =
        (channel == null && channelName == null)
            ? (compositeChannels ?? _slide?.compositeChannels)
            : compositeChannels;

    if (effectiveComposite != null && effectiveComposite.isNotEmpty) {
      return _readCompositeTileImage(
        x,
        y,
        effectiveComposite,
        slice: slice,
        windowCenter: windowCenter,
        windowWidth: windowWidth,
        autoWindow: autoWindow,
        cancelToken: cancelToken,
      );
    }

    final chIdx = _resolveChannelIndex(channel: channel, channelName: channelName);
    final loc = frameLocationForTile(x, y, channel: chIdx, slice: slice);
    if (loc == null) return null;

    final chInfo =
        (chIdx >= 0 && chIdx < channels.length) ? channels[chIdx] : null;
    final effCenter =
        windowCenter ?? _slide?.windowCenter ?? chInfo?.windowCenter;
    final effWidth =
        windowWidth ?? _slide?.windowWidth ?? chInfo?.windowWidth;
    final effAuto = autoWindow ?? _slide?.autoWindowLevel ?? false;

    final effColor = displayColor ??
        (applyDisplayColor
            ? (_slide?.activeChannelColor ?? chInfo?.displayColor)
            : null);

    return extractDicomFrameAsImage(
      loc.dicom,
      loc.frameIndex,
      windowCenter: effCenter,
      windowWidth: effWidth,
      autoWindow: effAuto,
      displayColor: effColor,
      cancelToken: cancelToken,
    );
  }

  Future<img.Image?> _readCompositeTileImage(
    int x,
    int y,
    List<DicomChannelBlend> blends, {
    int? slice,
    double? windowCenter,
    double? windowWidth,
    bool? autoWindow,
    CancellationToken? cancelToken,
  }) async {
    final effectiveTileW = tileWidth > 0 ? tileWidth : width;
    final effectiveTileH = tileHeight > 0 ? tileHeight : height;
    final pixelCount = effectiveTileW * effectiveTileH;
    if (pixelCount <= 0) return null;

    final activeBlends = <({
      DicomFile dicom,
      int frameIndex,
      DicomChannelBlend blend,
      DicomChannelInfo? info,
    })>[];

    for (final blend in blends) {
      if (blend.weight <= 0 || blend.color == 0) continue;
      final resolvedInfo = blend.channelIndex != null
          ? findChannel(blend.channelIndex)
          : findChannel(blend.channelName);
      if (resolvedInfo == null) continue;
      final loc = frameLocationForTile(
        x,
        y,
        channel: resolvedInfo.index,
        slice: slice,
      );
      if (loc == null) continue;
      activeBlends.add((
        dicom: loc.dicom,
        frameIndex: loc.frameIndex,
        blend: blend,
        info: resolvedInfo,
      ));
    }

    if (activeBlends.isEmpty) return null;

    final intensitiesList = await Future.wait(
      activeBlends.map((entry) {
        final c = entry.blend.windowCenter ??
            windowCenter ??
            _slide?.windowCenter ??
            entry.info?.windowCenter;
        final w = entry.blend.windowWidth ??
            windowWidth ??
            _slide?.windowWidth ??
            entry.info?.windowWidth;
        final auto =
            entry.blend.autoWindow ?? autoWindow ?? _slide?.autoWindowLevel ?? false;
        return extractDicomFrameIntensity8Bit(
          entry.dicom,
          entry.frameIndex,
          windowCenter: c,
          windowWidth: w,
          autoWindow: auto,
          cancelToken: cancelToken,
        );
      }),
    );

    if (cancelToken?.isCancelled == true) return null;

    final outRgb = Uint8List(pixelCount * 3);
    var anyChannelDecoded = false;

    for (var k = 0; k < activeBlends.length; k++) {
      final intensities = intensitiesList[k];
      if (intensities == null || intensities.isEmpty) continue;
      anyChannelDecoded = true;

      final blend = activeBlends[k].blend;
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

    if (!anyChannelDecoded) return null;

    return img.Image.fromBytes(
      width: effectiveTileW,
      height: effectiveTileH,
      bytes: outRgb.buffer,
      numChannels: 3,
      order: img.ChannelOrder.rgb,
    );
  }

  Future<Uint8List?> readImage({
    int? channel,
    String? channelName,
    int? slice,
    List<DicomChannelBlend>? compositeChannels,
    double? windowCenter,
    double? windowWidth,
    bool? autoWindow,
    CancellationToken? cancelToken,
  }) async {
    final effectiveComposite =
        compositeChannels ?? _slide?.compositeChannels;
    if (tilesAcross == 1 &&
        tilesDown == 1 &&
        (effectiveComposite == null || effectiveComposite.isEmpty) &&
        windowCenter == null &&
        windowWidth == null &&
        _slide?.windowCenter == null &&
        _slide?.windowWidth == null &&
        _slide?.activeChannelColor == null) {
      final bytes = await readTile(
        0,
        0,
        channel: channel,
        channelName: channelName,
        slice: slice,
        cancelToken: cancelToken,
      );
      if (bytes == null || bytes.isEmpty || cancelToken?.isCancelled == true) return null;
      if (_isEncodedRaster(bytes)) return bytes;
      final image = await readTileImage(
        0,
        0,
        channel: channel,
        channelName: channelName,
        slice: slice,
        cancelToken: cancelToken,
      );
      if (image == null) return null;
      return Uint8List.fromList(img.encodeJpg(image, quality: 90));
    }
    final image = await readRegion(
      0,
      0,
      width,
      height,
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

  Future<img.Image?> readImageDecoded({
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
    if (tilesAcross == 1 && tilesDown == 1) {
      return readTileImage(
        0,
        0,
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
    }
    return readRegion(
      0,
      0,
      width,
      height,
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
  }

  Future<img.Image?> readRegion(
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
    if (width <= 0 || height <= 0 || cancelToken?.isCancelled == true) {
      return null;
    }

    final isFluorescenceOrComposite =
        (compositeChannels ?? _slide?.compositeChannels)?.isNotEmpty == true ||
            channels.length > 1 ||
            metadata.bitsAllocated > 8 ||
            metadata.samplesPerPixel == 1;

    final output = img.Image(width: width, height: height);
    output.clear(
      isFluorescenceOrComposite
          ? img.ColorRgb8(0, 0, 0)
          : img.ColorRgb8(255, 255, 255),
    );

    final effectiveTileW = tileWidth > 0 ? tileWidth : this.width;
    final effectiveTileH = tileHeight > 0 ? tileHeight : this.height;

    final startCol = (x / effectiveTileW).floor();
    final endCol = ((x + width - 1) / effectiveTileW).floor();
    final startRow = (y / effectiveTileH).floor();
    final endRow = ((y + height - 1) / effectiveTileH).floor();

    final jobs = <({int col, int row})>[];
    for (var row = startRow; row <= endRow; row++) {
      for (var col = startCol; col <= endCol; col++) {
        if (containsTile(col, row)) {
          final loc = frameLocationForTile(
            col,
            row,
            channel: channel,
            channelName: channelName,
            slice: slice,
          );
          if (loc != null ||
              (compositeChannels ?? _slide?.compositeChannels)?.isNotEmpty == true) {
            jobs.add((col: col, row: row));
          }
        }
      }
    }

    final limit = dicom.maxConcurrency < 1 ? 1 : dicom.maxConcurrency;
    for (var i = 0; i < jobs.length; i += limit) {
      if (cancelToken?.isCancelled == true) return null;
      final batch = jobs.sublist(i, math.min(i + limit, jobs.length));
      final images = await Future.wait(batch.map((job) => readTileImage(
            job.col,
            job.row,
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
          )));
      for (var j = 0; j < batch.length; j++) {
        final tileImg = images[j];
        if (tileImg == null) continue;
        final col = batch[j].col;
        final row = batch[j].row;

        final tileLeft = col * effectiveTileW;
        final tileTop = row * effectiveTileH;

        final srcX = math.max(0, x - tileLeft);
        final srcY = math.max(0, y - tileTop);
        final dstX = math.max(0, tileLeft - x);
        final dstY = math.max(0, tileTop - y);

        final copyW = math.min(tileImg.width - srcX, width - dstX);
        final copyH = math.min(tileImg.height - srcY, height - dstY);

        if (copyW > 0 && copyH > 0) {
          img.compositeImage(
            output,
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
    return output;
  }

  SvsImageInfo info(String type, {double downsample = 1.0}) {
    final activeCh = _resolveChannelIndex();
    final chColor = (activeCh >= 0 && activeCh < channels.length)
        ? channels[activeCh].displayColor
        : null;
    return SvsImageInfo(
      type: type,
      width: width,
      height: height,
      tileWidth: tileWidth,
      tileHeight: tileHeight,
      compression: 'DICOM',
      displayColor: _slide?.activeChannelColor ?? chColor,
      downsample: downsample,
      properties: Map.of(properties),
    );
  }
}

/// Alias for [DicomSlideFile].
typedef DicomSlide = DicomSlideFile;

/// A wrapper over a DICOM WSI multi-file slide folder or set of DICOM files.
/// Implements [SvsFile] so it seamlessly integrates into OmniHisto viewing pipeline.
class DicomSlideFile extends SvsFile {
  final List<DicomRaster> levels = [];
  final Map<String, DicomRaster> associations = {};
  final List<DicomFile> sources = [];

  /// Currently selected 0-based channel index (default: `0`).
  int activeChannel = 0;

  /// Currently selected 0-based focal plane / slice index (`SliceProgressiveIndex`, default: `0`).
  int activeSlice = 0;

  /// Optional pseudo-color override (`0xRRGGBB`) for single-channel display.
  int? activeChannelColor;

  /// Optional Window Center override for 16-bit / monochrome normalization.
  double? windowCenter;

  /// Optional Window Width override for 16-bit / monochrome normalization.
  double? windowWidth;

  /// If `true`, automatically computes Window Center / Window Width from tile pixel range when not set.
  bool autoWindowLevel = false;

  /// Active multi-channel pseudo-color RGB composite configuration (e.g. DAPI + 2-3 markers).
  /// When non-null and non-empty, tile and region reads blend these channels into an RGB composite.
  List<DicomChannelBlend>? compositeChannels;

  DicomSlideFile(
    RandomAccessFile raf,
    Endian endian,
    String path,
    int maxConcurrency,
  ) : super(raf, endian, 0, false, path, maxConcurrency);

  /// Channels (markers / optical paths) available on this slide.
  List<DicomChannelInfo> get channels =>
      levels.isNotEmpty ? levels.first.channels : const [];

  /// Number of channels available on this slide.
  int get channelCount => levels.isNotEmpty ? levels.first.channelCount : 1;

  /// Number of focal planes / slices (`SliceProgressiveIndex`) on this slide.
  int get sliceCount => levels.isNotEmpty ? levels.first.sliceCount : 1;

  /// Finds a channel by 0-based [int] index, optical path `id`, or marker `name`.
  DicomChannelInfo? findChannel(Object channelIndexOrName) =>
      levels.isNotEmpty ? levels.first.findChannel(channelIndexOrName) : null;

  /// Selects a single active channel (marker) by 0-based [int] index or [String] name/ID,
  /// disabling multi-channel composite mode.
  bool selectChannel(
    Object channelIndexOrName, {
    int? displayColor,
    double? windowCenter,
    double? windowWidth,
    int? slice,
  }) {
    final resolved = findChannel(channelIndexOrName);
    if (resolved == null) return false;
    activeChannel = resolved.index;
    compositeChannels = null;
    if (displayColor != null) {
      activeChannelColor = displayColor;
    }
    if (windowCenter != null) this.windowCenter = windowCenter;
    if (windowWidth != null) this.windowWidth = windowWidth;
    if (slice != null) {
      activeSlice = slice.clamp(0, math.max(0, sliceCount - 1));
    }
    return true;
  }

  /// Sets or clears the multi-channel RGB composite configuration.
  void setCompositeChannels(
    List<DicomChannelBlend>? channels, {
    int? slice,
  }) {
    compositeChannels = (channels == null || channels.isEmpty)
        ? null
        : List<DicomChannelBlend>.unmodifiable(channels);
    if (slice != null) {
      activeSlice = slice.clamp(0, math.max(0, sliceCount - 1));
    }
  }

  /// Configures a pseudo-colored RGB composite combining DAPI (default Blue `0x0000FF`)
  /// with 1 to 3+ fluorescence markers (default Green, Red, Cyan, Magenta, Yellow).
  ///
  /// If [dapiChannel] is omitted, automatically detects a DAPI / Hoechst / DNA channel if present.
  List<DicomChannelBlend> configureDapiComposite({
    Object? dapiChannel,
    required List<Object> markers,
    List<int>? markerColors,
    int dapiColor = DicomChannelBlend.blueDapi,
    double dapiWeight = 1.0,
    double markerWeight = 1.0,
    double? windowCenter,
    double? windowWidth,
    bool? autoWindow,
  }) {
    final blends = <DicomChannelBlend>[];

    DicomChannelInfo? dapiInfo;
    if (dapiChannel != null) {
      dapiInfo = findChannel(dapiChannel);
    } else {
      for (final ch in channels) {
        if (ch.isDapi) {
          dapiInfo = ch;
          break;
        }
      }
    }

    if (dapiInfo != null) {
      blends.add(
        DicomChannelBlend(
          channelIndex: dapiInfo.index,
          channelName: dapiInfo.name,
          color: dapiColor,
          weight: dapiWeight,
          windowCenter: windowCenter ?? dapiInfo.windowCenter,
          windowWidth: windowWidth ?? dapiInfo.windowWidth,
          autoWindow: autoWindow,
        ),
      );
    }

    final palette = markerColors != null && markerColors.isNotEmpty
        ? markerColors
        : DicomChannelBlend.defaultMarkerPalette;

    for (var i = 0; i < markers.length; i++) {
      final target = markers[i];
      if (target is DicomChannelBlend) {
        blends.add(target);
        continue;
      }
      final info = findChannel(target);
      if (info == null) continue;
      final color = palette[i % palette.length];
      blends.add(
        DicomChannelBlend(
          channelIndex: info.index,
          channelName: info.name,
          color: color,
          weight: markerWeight,
          windowCenter: windowCenter ?? info.windowCenter,
          windowWidth: windowWidth ?? info.windowWidth,
          autoWindow: autoWindow,
        ),
      );
    }

    compositeChannels = List<DicomChannelBlend>.unmodifiable(blends);
    return compositeChannels!;
  }

  /// Configures Window Center / Window Width for 16-bit grayscale normalization.
  void setWindowLevel({
    double? center,
    double? width,
    bool? auto,
  }) {
    windowCenter = center;
    windowWidth = width;
    if (auto != null) {
      autoWindowLevel = auto;
    }
  }

  void ensureOpen() {
    if (isClosed) throw StateError('Cannot read from a closed DicomSlideFile');
  }

  void sortLevels() {
    levels.sort((a, b) => b.width.compareTo(a.width));
    if (levels.isEmpty) {
      throw const FormatException('No supported DICOM image levels found');
    }
    for (final level in levels) {
      level._slide = this;
    }
    for (final assoc in associations.values) {
      assoc._slide = this;
    }
  }

  SvsFullMetadata fullMetadata() {
    ensureOpen();
    final baseWidth = levels.isNotEmpty && levels.first.width > 0 ? levels.first.width.toDouble() : 1.0;
    return SvsFullMetadata(
      levels: [
        for (final level in levels)
          level.info('level', downsample: baseWidth / (level.width > 0 ? level.width : 1)),
      ],
      associations: {
        for (final entry in associations.entries)
          entry.key: entry.value.info(entry.key),
      },
    );
  }

  SvsMetadata metadata() {
    ensureOpen();
    final level = levels.first;
    final int activeCh =
        activeChannel.clamp(0, math.max(0, level.channels.length - 1));
    final chColor = activeCh < level.channels.length
        ? level.channels[activeCh].displayColor
        : null;
    return SvsMetadata(
      width: level.width,
      height: level.height,
      tileWidth: level.tileWidth,
      tileHeight: level.tileHeight,
      compression: 'DICOM',
      displayColor: activeChannelColor ?? chColor,
      properties: Map.of(level.properties),
    );
  }

  DicomRaster? levelAt(int index, int x, int y) {
    ensureOpen();
    if (index < 0 || index >= levels.length) return null;
    final level = levels[index];
    return level.containsTile(x, y) ? level : null;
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
    if (layerIndex < 0 || layerIndex >= levels.length) return null;
    return levels[layerIndex].readTile(
      tileX,
      tileY,
      channel: channel,
      channelName: channelName,
      slice: slice,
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
    if (layerIndex < 0 || layerIndex >= levels.length) return null;
    return levels[layerIndex].readTileImage(
      tileX,
      tileY,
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
    if (layerIndex < 0 || layerIndex >= levels.length) return null;
    return levels[layerIndex].readImage(
      channel: channel,
      channelName: channelName,
      slice: slice,
      compositeChannels: compositeChannels,
      windowCenter: windowCenter,
      windowWidth: windowWidth,
      autoWindow: autoWindow,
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
    if (layerIndex < 0 || layerIndex >= levels.length) return null;
    return levels[layerIndex].readRegion(
      x,
      y,
      width,
      height,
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
  }

  @override
  Future<void> close() async {
    for (final src in sources) {
      try {
        await src.close();
      } catch (_) {}
    }
    sources.clear();
    await super.close();
  }
}

/// Opens a DICOM WSI slide from a directory containing multiple `.dcm` files or from a single file.
///
/// Resolution pyramid levels are grouped by matrix dimensions (`TotalPixelMatrixColumns` x `TotalPixelMatrixRows`),
/// while channels (`OpticalPathSequence`, `Channel`) and focal planes (`SliceProgressiveIndex`) at the same
/// resolution are indexed within each level rather than flattened into separate pyramid levels.
///
/// When [seriesInstanceUid] is set, only instances of that series are loaded.
Future<DicomSlideFile?> openDicomFolder(
  String path, {
  int maxConcurrency = 4,
  String? seriesInstanceUid,
  Object? activeChannel,
  int activeSlice = 0,
  List<DicomChannelBlend>? compositeChannels,
  double? windowCenter,
  double? windowWidth,
  bool autoWindowLevel = false,
}) async {
  final isDir = await FileSystemEntity.isDirectory(path);
  final List<String> filePaths = [];

  if (isDir) {
    final dir = Directory(path);
    if (!await dir.exists()) return null;

    final entities = await dir.list(recursive: true, followLinks: false).toList();
    for (final entity in entities) {
      if (entity is File) {
        final segments = entity.uri.pathSegments;
        final name = segments.isEmpty ? entity.path : segments.last;
        if (name.startsWith('.') || name.toUpperCase() == 'DICOMDIR') continue;
        final lower = name.toLowerCase();
        if (lower.endsWith('.dcm') || lower.endsWith('.dicom') || await _fileHasDicomMagic(entity)) {
          filePaths.add(entity.path);
        }
      }
    }
  } else {
    final file = File(path);
    if (await file.exists()) {
      filePaths.add(path);
    }
  }

  if (filePaths.isEmpty) return null;

  filePaths.sort(DicomRaster._naturalCompare);

  final List<({DicomFile dicom, DicomMetadata meta})> parsedList = [];

  for (final filePath in filePaths) {
    try {
      final dicom = await openDicomFile(filePath, maxConcurrency: maxConcurrency);
      if (dicom != null) {
        final meta = await readDicomMetadata(dicom);
        if (meta != null && _seriesMatches(meta.seriesInstanceUid, seriesInstanceUid)) {
          parsedList.add((dicom: dicom, meta: meta));
        } else {
          await dicom.close();
        }
      }
    } catch (_) {}
  }

  if (parsedList.isEmpty) return null;

  final primaryRaf = parsedList.first.dicom.raf;
  final primaryEndian = parsedList.first.dicom.endian;
  final slide = DicomSlideFile(primaryRaf, primaryEndian, path, maxConcurrency);

  final levelGroups = <(int, int), List<({DicomFile dicom, DicomMetadata meta})>>{};

  for (final item in parsedList) {
    slide.sources.add(item.dicom);
    final meta = item.meta;
    final width =
        meta.totalPixelMatrixColumns > 0 ? meta.totalPixelMatrixColumns : meta.columns;
    final height =
        meta.totalPixelMatrixRows > 0 ? meta.totalPixelMatrixRows : meta.rows;
    final numFrames = meta.numberOfFrames > 0 ? meta.numberOfFrames : 1;

    if (meta.type == 'level') {
      levelGroups.putIfAbsent((width, height), () => []).add(item);
    } else if (meta.type == 'label') {
      slide.associations['label'] = DicomRaster.fromInstances(
        [item],
        width: width,
        height: height,
      );
    } else if (meta.type == 'macro') {
      slide.associations['macro'] = DicomRaster.fromInstances(
        [item],
        width: width,
        height: height,
      );
    } else if (meta.type == 'thumbnail') {
      slide.associations['thumbnail'] = DicomRaster.fromInstances(
        [item],
        width: width,
        height: height,
      );
    } else {
      if (numFrames > 1 ||
          width > 2048 ||
          meta.opticalPaths.isNotEmpty ||
          meta.sharedOpticalPathId != null ||
          meta.dimensionIndices.isNotEmpty) {
        levelGroups.putIfAbsent((width, height), () => []).add(item);
      } else {
        slide.associations['macro'] ??= DicomRaster.fromInstances(
          [item],
          width: width,
          height: height,
        );
      }
    }
  }

  for (final entry in levelGroups.entries) {
    final (w, h) = entry.key;
    final groupInstances = entry.value;
    slide.levels.add(
      DicomRaster.fromInstances(
        groupInstances,
        width: w,
        height: h,
      ),
    );
  }

  if (slide.levels.isEmpty) {
    if (slide.associations.isNotEmpty) {
      final promo = slide.associations.values.first;
      slide.levels.add(promo);
    } else {
      await slide.close();
      return null;
    }
  }

  slide.sortLevels();

  if (!slide.associations.containsKey('thumbnail') && slide.levels.isNotEmpty) {
    slide.associations['thumbnail'] = slide.levels.last;
  }

  slide.activeSlice = activeSlice.clamp(0, math.max(0, slide.sliceCount - 1));
  slide.windowCenter = windowCenter;
  slide.windowWidth = windowWidth;
  slide.autoWindowLevel = autoWindowLevel;
  if (activeChannel != null) {
    slide.selectChannel(activeChannel);
  }
  if (compositeChannels != null && compositeChannels.isNotEmpty) {
    slide.setCompositeChannels(compositeChannels);
  }

  return slide;
}

/// Convenience alias for [openDicomFolder].
Future<DicomSlideFile?> openDicomSlide(
  String path, {
  int maxConcurrency = 4,
  String? seriesInstanceUid,
  Object? activeChannel,
  int activeSlice = 0,
  List<DicomChannelBlend>? compositeChannels,
  double? windowCenter,
  double? windowWidth,
  bool autoWindowLevel = false,
}) =>
    openDicomFolder(
      path,
      maxConcurrency: maxConcurrency,
      seriesInstanceUid: seriesInstanceUid,
      activeChannel: activeChannel,
      activeSlice: activeSlice,
      compositeChannels: compositeChannels,
      windowCenter: windowCenter,
      windowWidth: windowWidth,
      autoWindowLevel: autoWindowLevel,
    );

bool _isEncodedRaster(Uint8List bytes) {
  if (bytes.length < 3) return false;
  if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
  return bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47;
}

bool _seriesMatches(String actual, String? wanted) {
  final filter = wanted?.trim();
  if (filter == null || filter.isEmpty) return true;
  return actual.trim() == filter;
}

Future<bool> _fileHasDicomMagic(File file) async {
  RandomAccessFile? raf;
  try {
    if (await file.length() < 132) return false;
    raf = await file.open(mode: FileMode.read);
    await raf.setPosition(128);
    final magic = await raf.read(4);
    return magic.length == 4 && String.fromCharCodes(magic) == 'DICM';
  } catch (_) {
    return false;
  } finally {
    await raf?.close();
  }
}
