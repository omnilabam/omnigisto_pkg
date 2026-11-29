import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import '../jpeg2000/jpeg2000.dart';

import '../../types/types.dart';

const int _dicomWindow = 1024 * 1024;
const int _maxInlineValue = 64 * 1024;
const int _maxBulkValue = 64 * 1024 * 1024;

const Set<String> _longVrs = {
  'OB',
  'OW',
  'OF',
  'SQ',
  'UT',
  'UN',
  'OD',
  'OL',
  'OV',
  'SV',
  'UC',
  'UR',
};

/// Represents an entry in `DimensionIndexSequence` (0020,9222).
class DicomDimensionIndex {
  final int dimensionIndexPointer;
  final int? functionalGroupPointer;
  final String? descriptionLabel;

  const DicomDimensionIndex({
    required this.dimensionIndexPointer,
    this.functionalGroupPointer,
    this.descriptionLabel,
  });

  bool get isColumn =>
      dimensionIndexPointer == DicomTag.columnPositionInTotalImagePixelMatrix;

  bool get isRow =>
      dimensionIndexPointer == DicomTag.rowPositionInTotalImagePixelMatrix;

  bool get isChannel {
    if (dimensionIndexPointer == DicomTag.opticalPathIdentifier ||
        functionalGroupPointer == DicomTag.opticalPathIdentificationSequence ||
        functionalGroupPointer == DicomTag.opticalPathSequence) {
      return true;
    }
    final label = descriptionLabel?.toLowerCase() ?? '';
    return label.contains('channel') ||
        label.contains('optical') ||
        label.contains('marker') ||
        label.contains('fluor') ||
        label.contains('wave') ||
        label.contains('cycle');
  }

  bool get isSlice {
    if (isChannel) return false;
    final label = descriptionLabel?.toLowerCase() ?? '';
    if (label.contains('slice') ||
        label.contains('focal') ||
        label.contains('z-stack') ||
        label.contains('zoffset') ||
        label.contains('plane') ||
        label.contains('progressive') ||
        label == 'z') {
      return true;
    }
    return dimensionIndexPointer == DicomTag.zOffsetInSlideCoordinateSystem ||
        dimensionIndexPointer == DicomTag.sliceLocation ||
        dimensionIndexPointer == DicomTag.inStackPositionNumber ||
        dimensionIndexPointer == DicomTag.sliceProgressionDirection;
  }

  @override
  String toString() =>
      'DicomDimensionIndex(pointer: 0x${dimensionIndexPointer.toRadixString(16).padLeft(8, '0')}, '
      'group: ${functionalGroupPointer != null ? '0x${functionalGroupPointer!.toRadixString(16).padLeft(8, '0')}' : null}, '
      'label: $descriptionLabel)';
}

/// Describes a single optical path / fluorescence channel (marker) in a multiplexed DICOM WSI.
class DicomChannelInfo {
  /// 0-based channel index within the resolution level / slide.
  final int index;

  /// Optical path or channel identifier (e.g. "0", "1", "DAPI").
  final String id;

  /// Human-readable marker or channel name (e.g. "DAPI", "CD3", "CD8", "Pan-CK").
  final String name;

  /// Optional optical path description from (0048,0107).
  final String? description;

  /// Recommended display RGB color (0xRRGGBB), if specified in metadata or inferred.
  final int? displayColor;

  /// Illumination wavelength in nanometers from (0022,0055), if present.
  final double? illuminationWaveLength;

  /// Default Window Center (0028,1050) for this channel, if present.
  final double? windowCenter;

  /// Default Window Width (0028,1051) for this channel, if present.
  final double? windowWidth;

  const DicomChannelInfo({
    required this.index,
    required this.id,
    required this.name,
    this.description,
    this.displayColor,
    this.illuminationWaveLength,
    this.windowCenter,
    this.windowWidth,
  });

  /// Returns `true` if this channel represents a nuclear DAPI / Hoechst / DNA counterstain.
  bool get isDapi {
    final lowerName = name.toLowerCase();
    final lowerId = id.toLowerCase();
    final lowerDesc = description?.toLowerCase() ?? '';
    return lowerName.contains('dapi') ||
        lowerId.contains('dapi') ||
        lowerDesc.contains('dapi') ||
        lowerName.contains('hoechst') ||
        lowerDesc.contains('hoechst') ||
        lowerName.startsWith('dna');
  }

  DicomChannelInfo copyWith({
    int? index,
    String? id,
    String? name,
    String? description,
    int? displayColor,
    double? illuminationWaveLength,
    double? windowCenter,
    double? windowWidth,
  }) {
    return DicomChannelInfo(
      index: index ?? this.index,
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      displayColor: displayColor ?? this.displayColor,
      illuminationWaveLength:
          illuminationWaveLength ?? this.illuminationWaveLength,
      windowCenter: windowCenter ?? this.windowCenter,
      windowWidth: windowWidth ?? this.windowWidth,
    );
  }

  @override
  String toString() =>
      'DicomChannelInfo(index: $index, id: $id, name: $name, '
      'displayColor: ${displayColor != null ? '0x${displayColor!.toRadixString(16).padLeft(6, '0')}' : null})';
}

/// Per-frame position, channel, slice, and VOI LUT descriptor parsed from `PerFrameFunctionalGroupsSequence`.
class DicomFrameDescriptor {
  final int? colPos;
  final int? rowPos;
  final String? opticalPathId;
  final List<int>? dimensionIndexValues;
  final int? inStackPositionNumber;
  final int? temporalPositionIndex;
  final double? zOffset;
  final double? windowCenter;
  final double? windowWidth;
  final double? rescaleSlope;
  final double? rescaleIntercept;
  final int? segmentNumber;

  const DicomFrameDescriptor({
    this.colPos,
    this.rowPos,
    this.opticalPathId,
    this.dimensionIndexValues,
    this.inStackPositionNumber,
    this.temporalPositionIndex,
    this.zOffset,
    this.windowCenter,
    this.windowWidth,
    this.rescaleSlope,
    this.rescaleIntercept,
    this.segmentNumber,
  });
}

/// Represents a DICOM Window Center / Window Width pair.
class DicomWindowLevel {
  final double center;
  final double width;

  const DicomWindowLevel({required this.center, required this.width});

  @override
  String toString() => 'DicomWindowLevel(center: $center, width: $width)';
}

/// Represents an open DICOM file handle and metadata parsed from its header.
class DicomFile {
  final RandomAccessFile raf;
  final Endian endian;
  final Map<int, dynamic> tags;
  final List<int> basicOffsetTable;
  final List<int> extendedOffsetTable;
  final List<int> extendedOffsetTableLengths;
  final int firstFragmentOffset;
  final bool isEncapsulated;
  final String transferSyntax;
  final int pixelDataLength;

  final String? filePath;

  /// Byte offset added to Extended Offset Table values.
  ///
  /// DICOM measures those values from the first byte of the Basic Offset Table
  /// item. Some files (and the synthetic fixtures) measure them from the first
  /// fragment item instead. The base is chosen by checking which candidate
  /// lands on a fragment item tag.
  final int _extendedOffsetBase;
  final List<({int colPos, int rowPos})>? perFramePositions;
  final List<DicomDimensionIndex> dimensionIndices;
  final List<DicomChannelInfo> opticalPaths;
  final List<DicomFrameDescriptor>? perFrameDescriptors;

  final int _maxConcurrency;
  int _effectiveMaxConcurrency;
  bool _isClosed = false;

  final List<RandomAccessFile> _allHandles = [];
  final List<RandomAccessFile> _availableHandles = [];
  final List<RandomAccessFile> _busyHandles = [];
  final List<Completer<RandomAccessFile?>> _waiters = [];

  Uint64List _fragmentOffsets = Uint64List(0);
  Uint32List _fragmentLengths = Uint32List(0);
  bool _fragmentIndexComplete = false;
  Future<void>? _fragmentIndexFuture;

  DicomFile(
    this.raf,
    this.endian,
    this.tags,
    this.basicOffsetTable,
    this.firstFragmentOffset,
    this.isEncapsulated,
    this.transferSyntax,
    this.pixelDataLength, [
    this.filePath,
    int maxConcurrency = 4,
    List<int>? extendedOffsetTable,
    List<int>? extendedOffsetTableLengths,
    int? extendedOffsetBase,
    this.perFramePositions,
    this.dimensionIndices = const [],
    this.opticalPaths = const [],
    this.perFrameDescriptors,
  ])  : extendedOffsetTable = extendedOffsetTable ??
            (tags[DicomTag.extendedOffsetTable] is List<int>
                ? tags[DicomTag.extendedOffsetTable] as List<int>
                : const []),
        extendedOffsetTableLengths = extendedOffsetTableLengths ??
            (tags[DicomTag.extendedOffsetTableLengths] is List<int>
                ? tags[DicomTag.extendedOffsetTableLengths] as List<int>
                : const []),
        _extendedOffsetBase = extendedOffsetBase ?? firstFragmentOffset,
        _maxConcurrency = maxConcurrency < 1 ? 1 : maxConcurrency,
        _effectiveMaxConcurrency = maxConcurrency < 1 ? 1 : maxConcurrency {
    _allHandles.add(raf);
    _availableHandles.add(raf);
  }

  /// Maximum number of file handles used for parallel reads.
  int get maxConcurrency => _maxConcurrency;

  Future<int?> getFrameOffset(int frameIndex, {CancellationToken? cancelToken}) async {
    final located = await _locateFrame(frameIndex, cancelToken: cancelToken);
    return located?.itemOffset;
  }

  Future<Uint8List?> _readFrame(int frameIndex, {CancellationToken? cancelToken}) async {
    final located = await _locateFrame(frameIndex, cancelToken: cancelToken);
    if (located == null || cancelToken?.isCancelled == true) return null;

    if (located.directPayload && located.payloadLength != null) {
      if (located.payloadLength! <= 0) return Uint8List(0);
      return readBytesAt(located.itemOffset + 8, located.payloadLength!, cancelToken: cancelToken);
    }

    final next = located.nextItemOffset;
    if (next != null && next > located.itemOffset) {
      final raw = await readBytesAt(located.itemOffset, next - located.itemOffset, cancelToken: cancelToken);
      if (cancelToken?.isCancelled == true) return null;
      return _concatFragments(raw, endian, payloadLimit: located.payloadLength);
    }

    if (located.payloadLength != null) {
      return _readFrameByLength(located.itemOffset, located.payloadLength!, cancelToken);
    }

    final head = await readBytesAt(located.itemOffset, 8, cancelToken: cancelToken);
    if (head.length < 8 || cancelToken?.isCancelled == true) return null;
    final bd = ByteData.sublistView(head);
    if (bd.getUint16(0, endian) != 0xFFFE || bd.getUint16(2, endian) != 0xE000) return null;
    final len = bd.getUint32(4, endian);
    if (len == 0xFFFFFFFF) return null;
    return readBytesAt(located.itemOffset + 8, len, cancelToken: cancelToken);
  }

  Future<Uint8List?> _readFrameByLength(
    int itemOffset,
    int payloadLength,
    CancellationToken? cancelToken,
  ) async {
    var extra = 0;
    while (extra <= payloadLength + 8 * 4096) {
      if (cancelToken?.isCancelled == true) return null;
      final rawLen = 8 + payloadLength + extra;
      final raw = await readBytesAt(itemOffset, rawLen, cancelToken: cancelToken);
      if (cancelToken?.isCancelled == true) return null;
      final parsed = _concatFragments(raw, endian, payloadLimit: payloadLength);
      if (parsed != null) return parsed;
      if (raw.length < rawLen) return null;
      extra = extra == 0 ? 64 : extra * 4;
    }
    return null;
  }

  Future<_FrameLoc?> _locateFrame(int frameIndex, {CancellationToken? cancelToken}) async {
    if (_isClosed) throw StateError('Closed');
    if (cancelToken?.isCancelled == true || frameIndex < 0) return null;

    if (extendedOffsetTable.isNotEmpty && frameIndex < extendedOffsetTable.length) {
      final itemOffset = _extendedOffsetBase + extendedOffsetTable[frameIndex];
      int? next;
      if (frameIndex + 1 < extendedOffsetTable.length) {
        final candidate = _extendedOffsetBase + extendedOffsetTable[frameIndex + 1];
        if (candidate > itemOffset) next = candidate;
      }
      int? payload;
      if (frameIndex < extendedOffsetTableLengths.length) {
        payload = extendedOffsetTableLengths[frameIndex];
      }
      return _FrameLoc(itemOffset, next, payload, directPayload: false);
    }

    if (basicOffsetTable.isNotEmpty && frameIndex < basicOffsetTable.length) {
      final botOffset = basicOffsetTable[frameIndex];
      if (botOffset != 0xFFFFFFFF) {
        final itemOffset = firstFragmentOffset + botOffset;
        int? next;
        if (frameIndex + 1 < basicOffsetTable.length && basicOffsetTable[frameIndex + 1] != 0xFFFFFFFF) {
          final candidate = firstFragmentOffset + basicOffsetTable[frameIndex + 1];
          if (candidate > itemOffset) next = candidate;
        }
        return _FrameLoc(itemOffset, next, null, directPayload: false);
      }
    }

    if (!isEncapsulated || firstFragmentOffset <= 0) return null;
    await _ensureFragmentIndex(cancelToken);
    if (cancelToken?.isCancelled == true || frameIndex >= _fragmentOffsets.length) return null;
    return _FrameLoc(
      _fragmentOffsets[frameIndex],
      null,
      _fragmentLengths[frameIndex],
      directPayload: true,
    );
  }

  Future<void> _ensureFragmentIndex(CancellationToken? cancelToken) async {
    while (!_fragmentIndexComplete) {
      if (_isClosed) throw StateError('Closed');
      if (cancelToken?.isCancelled == true) return;
      var pending = _fragmentIndexFuture;
      if (pending == null) {
        pending = _scanAllFragments(cancelToken);
        _fragmentIndexFuture = pending;
      }
      await pending;
      if (!_fragmentIndexComplete && identical(_fragmentIndexFuture, pending)) {
        _fragmentIndexFuture = null;
      }
    }
  }

  Future<void> _scanAllFragments(CancellationToken? cancelToken) async {
    final handle = await _acquireHandle(cancelToken: cancelToken);
    if (handle == null) return;
    try {
      if (cancelToken?.isCancelled == true) return;
      final fileLength = await handle.length();
      final offsets = <int>[];
      final lengths = <int>[];
      var offset = firstFragmentOffset;
      Uint8List buf = Uint8List(0);
      var bufStart = 0;

      bool inBuf(int pos, int count) => pos >= bufStart && pos + count <= bufStart + buf.length;

      while (offset + 8 <= fileLength) {
        if (cancelToken?.isCancelled == true) return;
        if (!inBuf(offset, 8)) {
          await handle.setPosition(offset);
          final head = await handle.read(8);
          if (head.length < 8) break;
          final parsed = _fragmentHeader(head, endian);
          if (parsed == null) break;
          offsets.add(offset);
          lengths.add(parsed);
          if (parsed <= _dicomWindow && offset + 8 < fileLength) {
            final aheadCount = math.min(_dicomWindow, fileLength - (offset + 8));
            final ahead = await handle.read(aheadCount);
            buf = Uint8List(head.length + ahead.length);
            buf.setRange(0, head.length, head);
            buf.setRange(head.length, buf.length, ahead);
            bufStart = offset;
          } else {
            buf = Uint8List(0);
          }
          offset += 8 + parsed;
          continue;
        }

        final index = offset - bufStart;
        final parsed = _fragmentHeader(Uint8List.sublistView(buf, index, index + 8), endian);
        if (parsed == null) break;
        offsets.add(offset);
        lengths.add(parsed);
        offset += 8 + parsed;
      }

      _fragmentOffsets = Uint64List.fromList(offsets);
      _fragmentLengths = Uint32List.fromList(lengths);
      _fragmentIndexComplete = true;
    } finally {
      _releaseHandle(handle);
    }
  }

  Future<RandomAccessFile?> _acquireHandle({CancellationToken? cancelToken}) async {
    if (_isClosed) throw StateError('Closed');
    if (cancelToken?.isCancelled == true) return null;

    if (_availableHandles.isNotEmpty) {
      final handle = _availableHandles.removeLast();
      _busyHandles.add(handle);
      return handle;
    }

    final effectivePath = filePath ?? (raf.path.isNotEmpty ? raf.path : null);
    if (_allHandles.length < _effectiveMaxConcurrency && effectivePath != null) {
      try {
        final newHandle = await File(effectivePath).open(mode: FileMode.read);
        if (_isClosed || cancelToken?.isCancelled == true) {
          await newHandle.close();
          return null;
        }
        _allHandles.add(newHandle);
        _busyHandles.add(newHandle);
        return newHandle;
      } catch (_) {
        _effectiveMaxConcurrency = _allHandles.isEmpty ? 1 : _allHandles.length;
      }
    }

    if (cancelToken?.isCancelled == true || _isClosed) return null;

    final completer = Completer<RandomAccessFile?>();
    _waiters.add(completer);
    void onCancel() {
      if (!completer.isCompleted) {
        _waiters.remove(completer);
        completer.complete(null);
      }
    }

    cancelToken?.addListener(onCancel);
    try {
      return await completer.future;
    } finally {
      cancelToken?.removeListener(onCancel);
    }
  }

  void _releaseHandle(RandomAccessFile handle) {
    _busyHandles.remove(handle);
    if (_isClosed) {
      handle.close();
      return;
    }
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) {
        _busyHandles.add(handle);
        waiter.complete(handle);
        return;
      }
    }
    if (!_availableHandles.contains(handle)) {
      _availableHandles.add(handle);
    }
  }

  Future<Uint8List> readBytesAt(int offset, int count, {CancellationToken? cancelToken}) async {
    if (_isClosed) throw StateError('Closed');
    if (count <= 0 || cancelToken?.isCancelled == true) return Uint8List(0);
    final handle = await _acquireHandle(cancelToken: cancelToken);
    if (handle == null) return Uint8List(0);
    try {
      if (cancelToken?.isCancelled == true) return Uint8List(0);
      await handle.setPosition(offset);
      return await handle.read(count);
    } finally {
      _releaseHandle(handle);
    }
  }

  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    final waiters = List<Completer<RandomAccessFile?>>.from(_waiters);
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete(null);
    }
    final handles = List<RandomAccessFile>.from(_allHandles);
    _allHandles.clear();
    _availableHandles.clear();
    _busyHandles.clear();
    for (final handle in handles) {
      try {
        await handle.close();
      } catch (_) {}
    }
  }
}

class _FrameLoc {
  final int itemOffset;
  final int? nextItemOffset;
  final int? payloadLength;
  final bool directPayload;

  const _FrameLoc(this.itemOffset, this.nextItemOffset, this.payloadLength, {required this.directPayload});
}

int? _fragmentHeader(Uint8List head, Endian endian) {
  if (head.length < 8) return null;
  final bd = ByteData.sublistView(head);
  if (bd.getUint16(0, endian) != 0xFFFE || bd.getUint16(2, endian) != 0xE000) return null;
  final itemLen = bd.getUint32(4, endian);
  if (itemLen == 0xFFFFFFFF) return null;
  return itemLen;
}

Uint8List? _concatFragments(Uint8List raw, Endian endian, {int? payloadLimit}) {
  if (raw.length < 8) return null;
  final out = BytesBuilder(copy: false);
  var pos = 0;
  var accumulated = 0;
  while (pos + 8 <= raw.length) {
    final bd = ByteData.sublistView(raw, pos, pos + 8);
    if (bd.getUint16(0, endian) != 0xFFFE || bd.getUint16(2, endian) != 0xE000) break;
    final len = bd.getUint32(4, endian);
    if (len == 0xFFFFFFFF) return null;
    final start = pos + 8;
    final end = start + len;
    if (end > raw.length) return null;
    out.add(Uint8List.sublistView(raw, start, end));
    accumulated += len;
    pos = end;
    if (payloadLimit != null && accumulated >= payloadLimit) break;
  }
  if (out.isEmpty) return null;
  if (payloadLimit != null && accumulated < payloadLimit) return null;
  return out.takeBytes();
}

class DicomTag {
  static const int fileMetaInformationGroupLength = 0x00020000;
  static const int transferSyntaxUid = 0x00020010;
  static const int imageType = 0x00080008;
  static const int sopClassUid = 0x00080016;
  static const int sopInstanceUid = 0x00080018;
  static const int codeValue = 0x00080100;
  static const int codeMeaning = 0x00080104;
  static const int seriesDescription = 0x0008103E;
  static const int studyInstanceUid = 0x0020000D;
  static const int seriesInstanceUid = 0x0020000E;
  static const int instanceNumber = 0x00200013;
  static const int sliceLocation = 0x00201041;
  static const int imageComments = 0x00204000;
  static const int stackId = 0x00209056;
  static const int inStackPositionNumber = 0x00209057;
  static const int frameContentSequence = 0x00209111;
  static const int temporalPositionIndex = 0x00209128;
  static const int dimensionIndexValues = 0x00209157;
  static const int concatenationUid = 0x00209161;
  static const int inConcatenationNumber = 0x00209162;
  static const int inConcatenationTotalNumber = 0x00209163;
  static const int dimensionOrganizationUid = 0x00209164;
  static const int dimensionIndexPointer = 0x00209165;
  static const int functionalGroupPointer = 0x00209167;
  static const int dimensionOrganizationSequence = 0x00209221;
  static const int dimensionIndexSequence = 0x00209222;
  static const int concatenationFrameOffsetNumber = 0x00209228;
  static const int dimensionOrganizationType = 0x00209311;
  static const int dimensionDescriptionLabel = 0x00209421;
  static const int channelDescriptionCodeSequence = 0x0022001A;
  static const int illuminationWaveLength = 0x00220055;
  static const int samplesPerPixel = 0x00280002;
  static const int photometricInterpretation = 0x00280004;
  static const int planarConfiguration = 0x00280006;
  static const int numberOfFrames = 0x00280008;
  static const int rows = 0x00280010;
  static const int columns = 0x00280011;
  static const int pixelSpacing = 0x00280030;
  static const int bitsAllocated = 0x00280100;
  static const int bitsStored = 0x00280101;
  static const int highBit = 0x00280102;
  static const int pixelRepresentation = 0x00280103;
  static const int smallestImagePixelValue = 0x00280106;
  static const int largestImagePixelValue = 0x00280107;
  static const int windowCenter = 0x00281050;
  static const int windowWidth = 0x00281051;
  static const int rescaleIntercept = 0x00281052;
  static const int rescaleSlope = 0x00281053;
  static const int windowCenterWidthExplanation = 0x00281055;
  static const int iccProfile = 0x00282000;
  static const int lossyImageCompression = 0x00282110;
  static const int lossyImageCompressionMethod = 0x00282114;
  static const int pixelMeasuresSequence = 0x00289110;
  static const int frameVoiLutSequence = 0x00289132;
  static const int pixelValueTransformationSequence = 0x00289145;
  static const int imagedVolumeWidth = 0x00480001;
  static const int imagedVolumeHeight = 0x00480002;
  static const int imagedVolumeDepth = 0x00480003;
  static const int totalPixelMatrixColumns = 0x00480006;
  static const int totalPixelMatrixRows = 0x00480007;
  static const int opticalPathSequence = 0x00480105;
  static const int opticalPathIdentifier = 0x00480106;
  static const int opticalPathDescription = 0x00480107;
  static const int illuminationColorCodeSequence = 0x00480108;
  static const int recommendedDisplayCielabValue = 0x00480115;
  static const int opticalPathIdentificationSequence = 0x00480207;
  static const int zOffsetInSlideCoordinateSystem = 0x0048020E;
  static const int planePositionSlideSequence = 0x0048021A;
  static const int columnPositionInTotalImagePixelMatrix = 0x0048021E;
  static const int rowPositionInTotalImagePixelMatrix = 0x0048021F;
  static const int totalPixelMatrixFocalPlanes = 0x00480303;
  static const int sharedFunctionalGroupsSequence = 0x52009229;
  static const int perFrameFunctionalGroupsSequence = 0x52009230;
  static const int sliceProgressionDirection = 0x00540500;
  static const int segmentRecommendedDisplayCielabValue = 0x0062000D;
  static const int contentLabel = 0x00700080;
  static const int contentDescription = 0x00700081;
  static const int extendedOffsetTable = 0x7FE00001;
  static const int extendedOffsetTableLengths = 0x7FE00002;
  static const int pixelData = 0x7FE00010;

  // Dates / Times
  static const int instanceCreationDate = 0x00080012;
  static const int instanceCreationTime = 0x00080013;
  static const int contentDate = 0x00080023;
  static const int contentTime = 0x00080033;
  static const int acquisitionDateTime = 0x0008002A;

  // Encapsulated Document (Group 0042)
  static const int encapsulatedDocumentTitle = 0x00420010;
  static const int encapsulatedDocument = 0x00420011;
  static const int mimeTypeOfEncapsulatedDocument = 0x00420012;

  // Structured Reporting (Group 0040)
  static const int verificationDateTime = 0x0040A030;
  static const int observationDateTime = 0x0040A032;
  static const int relationshipType = 0x0040A010;
  static const int valueType = 0x0040A040;
  static const int conceptNameCodeSequence = 0x0040A043;
  static const int textValue = 0x0040A160;
  static const int conceptCodeSequence = 0x0040A168;
  static const int numericValueSequence = 0x0040A300;
  static const int numericValue = 0x0040A30A;
  static const int completionFlag = 0x0040A491;
  static const int verificationFlag = 0x0040A493;
  static const int contentSequence = 0x0040A730;

  // Graphics & Presentation (Group 0070)
  static const int graphicData = 0x00700022;
  static const int graphicType = 0x00700023;

  // Segmentation (Group 0062)
  static const int segmentationType = 0x00620001;
  static const int segmentSequence = 0x00620002;
  static const int segmentedPropertyCategoryCodeSequence = 0x00620003;
  static const int segmentNumber = 0x00620004;
  static const int segmentLabel = 0x00620005;
  static const int segmentDescription = 0x00620006;
  static const int segmentedPropertyTypeCodeSequence = 0x00620008;
  static const int segmentedPropertyTypeCodeSequence0F = 0x0062000F;
  static const int segmentAlgorithmType = 0x0066002C;
  static const int segmentAlgorithmName = 0x00620009;
  static const int segmentIdentificationSequence = 0x0062000A;
  static const int referencedSegmentNumber = 0x0062000B;
  static const int recommendedDisplayRgbValue = 0x0062000E;

  // Microscopy Bulk Simple Annotations (Group 0069, 006A, 0066)
  static const int algorithmName = 0x0066002D;
  static const int algorithmFamilyCodeSequence = 0x0066002F;
  static const int algorithmVersion = 0x00660031;
  static const int algorithmParameters = 0x00660032;
  static const int pointCoordinatesData66 = 0x00660016;
  static const int doublePointCoordinatesData66 = 0x00660022;
  static const int longPrimitivePointIndexList = 0x00660040;

  static const int annotationGroupSequence69 = 0x00690005;
  static const int annotationGroupSequence6A = 0x006A0002;
  static const int annotationGroupNumber69 = 0x00690007;
  static const int annotationGroupNumber6A = 0x006A0007;
  static const int annotationGroupLabel69 = 0x00690002;
  static const int annotationGroupLabel6A = 0x006A0002;
  static const int annotationGroupDescription69 = 0x00690003;
  static const int annotationGroupDescription6A = 0x006A0003;
  static const int pointCoordinatesData69 = 0x0069000D;
  static const int doublePointCoordinatesData69 = 0x0069000E;
  static const int numberOfItemsInGroup69 = 0x0069000C;
  static const int pointsPerObject69 = 0x0069000C;
  static const int recommendedDisplayCielabValue69 = 0x00690006;
  static const int recommendedDisplayCielabValue6A = 0x006A0006;
  static const int recommendedDisplayRgbValue69 = 0x00690008;
  static const int annotationPropertyCategoryCodeSequence6A = 0x006A0009;
  static const int annotationPropertyTypeCodeSequence6A = 0x006A0008;
}

Future<DicomFile?> openDicomFile(String path, {int maxConcurrency = 4}) async {
  final file = File(path);
  if (!await file.exists()) return null;

  final raf = await file.open(mode: FileMode.read);
  var success = false;
  try {
    final length = await raf.length();
    if (length < 132) return null;

    final reader = _Reader(raf, length);
    await reader.ensure(128, 4);
    if (reader.remaining(128) < 4) return null;
    final magic = reader.slice(128, 4);
    if (String.fromCharCodes(magic) != 'DICM') return null;

    final state = _OpenState();
    await _parseDataset(reader, state, 132, end: null, depth: 0, stopAt: null);
    if (state.stoppedEarly && state.tags.isEmpty && !state.sawPixelData) return null;

    final eotBase = await _resolveExtendedOffsetBase(reader, state);

    success = true;
    return DicomFile(
      raf,
      state.endian,
      state.tags,
      state.basicOffsetTable,
      state.firstFragmentOffset,
      state.isEncapsulated,
      state.transferSyntax,
      state.pixelDataLength,
      path,
      maxConcurrency,
      state.extendedOffsetTable,
      state.extendedOffsetTableLengths,
      eotBase,
      state.perFramePositions,
      List<DicomDimensionIndex>.unmodifiable(state.dimensionIndices),
      List<DicomChannelInfo>.unmodifiable(state.opticalPaths),
      state.perFrameDescriptors != null
          ? List<DicomFrameDescriptor>.unmodifiable(state.perFrameDescriptors!)
          : null,
    );
  } finally {
    if (!success) {
      await raf.close();
    }
  }
}

class _OpenState {
  final Map<int, dynamic> tags = {};
  String transferSyntax = '1.2.840.10008.1.2.1';
  bool isExplicitVr = true;
  Endian endian = Endian.little;
  bool inFileMeta = true;
  bool isEncapsulated = false;
  bool sawPixelData = false;
  bool stoppedEarly = false;
  List<int> basicOffsetTable = Uint32List(0);
  List<int> extendedOffsetTable = const [];
  List<int> extendedOffsetTableLengths = const [];
  List<({int colPos, int rowPos})>? perFramePositions;
  final List<DicomDimensionIndex> dimensionIndices = [];
  final List<DicomChannelInfo> opticalPaths = [];
  List<DicomFrameDescriptor>? perFrameDescriptors;
  int firstFragmentOffset = 0;
  int botItemOffset = 0;
  int pixelDataLength = 0;
}

class _Elem {
  final int tag;
  final String vr;
  final int vl;
  final int dataOffset;

  const _Elem(this.tag, this.vr, this.vl, this.dataOffset);
}

class _Reader {
  final RandomAccessFile raf;
  final int length;
  Uint8List buf = Uint8List(0);
  int start = 0;

  _Reader(this.raf, this.length);

  int remaining(int offset) {
    if (offset < start) return 0;
    final end = start + buf.length;
    if (offset >= end) return 0;
    return end - offset;
  }

  Future<void> ensure(int offset, int count) async {
    if (count <= 0) return;
    if (offset >= start && offset + count <= start + buf.length) return;
    if (offset < 0 || offset >= length) {
      buf = Uint8List(0);
      start = offset;
      return;
    }
    final n = math.min(math.max(count, _dicomWindow), length - offset);
    await raf.setPosition(offset);
    buf = await raf.read(n);
    start = offset;
  }

  ByteData view(int offset, int count) {
    final index = offset - start;
    return ByteData.sublistView(buf, index, index + count);
  }

  Uint8List slice(int offset, int count) {
    final index = offset - start;
    return Uint8List.sublistView(buf, index, index + count);
  }
}

Future<void> _parseDataset(
  _Reader reader,
  _OpenState state,
  int offset, {
  required int? end,
  required int depth,
  required int? stopAt,
  Map<int, dynamic>? targetTags,
}) async {
  if (depth > 12) return;
  final tagsMap = targetTags ?? state.tags;
  while (offset + 8 <= reader.length && (end == null || offset < end)) {
    final headerNeed = math.min(12, reader.length - offset);
    if (headerNeed < 8) return;
    await reader.ensure(offset, headerNeed);
    if (reader.remaining(offset) < 8) return;

    final headerEndian = state.inFileMeta ? Endian.little : state.endian;
    final preview = reader.view(offset, math.min(12, reader.remaining(offset)));
    final group = preview.getUint16(0, headerEndian);
    final element = preview.getUint16(2, headerEndian);
    final tag = (group << 16) | element;

    if (state.inFileMeta && group != 0x0002) {
      state.inFileMeta = false;
    }

    if (tag == stopAt) return;

    if (tag == 0xFFFEE000 || tag == 0xFFFEE00D || tag == 0xFFFEE0DD) {
      if (reader.remaining(offset) < 8) return;
      final itemLen = reader.view(offset, 8).getUint32(4, headerEndian);
      if (tag == 0xFFFEE0DD || tag == 0xFFFEE00D) return;
      if (itemLen == 0xFFFFFFFF) {
        offset += 8;
        continue;
      }
      offset += 8 + itemLen;
      continue;
    }

    final elem = _decodeElement(reader, state, offset, preview, group, tag);
    if (elem == null) return;

    if (tag == DicomTag.pixelData && depth == 0) {
      await _readPixelData(reader, state, elem);
      state.sawPixelData = true;
      state.stoppedEarly = true;
      return;
    }

    if (tag == DicomTag.perFrameFunctionalGroupsSequence && depth == 0) {
      offset = await _parsePerFrameFunctionalGroups(reader, state, elem.dataOffset, elem.vl);
      continue;
    }

    if (tag == DicomTag.dimensionIndexSequence) {
      offset = await _parseDimensionIndexSequence(reader, state, elem.dataOffset, elem.vl);
      continue;
    }

    if (tag == DicomTag.opticalPathSequence) {
      offset = await _parseOpticalPathSequence(reader, state, elem.dataOffset, elem.vl);
      continue;
    }

    if (tag == DicomTag.encapsulatedDocument) {
      if (elem.vl == 0xFFFFFFFF) {
        final enc = await _readEncapsulatedStream(reader, state.endian, elem.dataOffset);
        tagsMap[tag] = enc.data;
        offset = enc.nextOffset;
        continue;
      } else if (elem.vl > 0 && elem.vl <= _maxBulkValue) {
        await reader.ensure(elem.dataOffset, elem.vl);
        if (reader.remaining(elem.dataOffset) >= elem.vl) {
          tagsMap[tag] = Uint8List.fromList(reader.slice(elem.dataOffset, elem.vl));
        }
        offset = elem.dataOffset + elem.vl;
        continue;
      }
    }

    if (elem.vl == 0xFFFFFFFF) {
      final seqResult = await _parseSequenceItems(reader, state, elem.dataOffset, null, depth + 1);
      tagsMap[tag] = seqResult.items;
      if (tag == DicomTag.sharedFunctionalGroupsSequence && seqResult.items.isNotEmpty) {
        _flattenSharedFunctionalGroup(tagsMap, seqResult.items.first);
      }
      offset = seqResult.nextOffset;
      continue;
    }

    if (elem.vr == 'SQ' || _isKnownSequence(tag)) {
      final seqEnd = elem.dataOffset + elem.vl;
      final seqResult = await _parseSequenceItems(reader, state, elem.dataOffset, seqEnd, depth + 1);
      tagsMap[tag] = seqResult.items;
      if (tag == DicomTag.sharedFunctionalGroupsSequence && seqResult.items.isNotEmpty) {
        _flattenSharedFunctionalGroup(tagsMap, seqResult.items.first);
      }
      offset = seqEnd;
      continue;
    }

    if (_shouldKeepValue(tag, elem.vl)) {
      await reader.ensure(elem.dataOffset, elem.vl);
      if (reader.remaining(elem.dataOffset) < elem.vl) return;
      final bytes = Uint8List.fromList(reader.slice(elem.dataOffset, elem.vl));
      final value = _parseValue(tag, elem.vr, bytes, state.endian);
      tagsMap[tag] = value;
      if (tag == DicomTag.extendedOffsetTable && value is List<int>) {
        state.extendedOffsetTable = value;
      } else if (tag == DicomTag.extendedOffsetTableLengths && value is List<int>) {
        state.extendedOffsetTableLengths = value;
      } else if (tag == DicomTag.transferSyntaxUid && value is String) {
        state.transferSyntax = value;
        if (value == '1.2.840.10008.1.2') {
          state.isExplicitVr = false;
        } else if (value == '1.2.840.10008.1.2.2') {
          state.isExplicitVr = true;
          state.endian = Endian.big;
        }
      }
    }

    offset = elem.dataOffset + elem.vl;
  }
}

_Elem? _decodeElement(
  _Reader reader,
  _OpenState state,
  int offset,
  ByteData preview,
  int group,
  int tag,
) {
  final inMeta = group == 0x0002;
  final headerEndian = inMeta ? Endian.little : state.endian;
  final explicitVr = inMeta || state.isExplicitVr;
  if (!explicitVr) {
    if (reader.remaining(offset) < 8) return null;
    final vl = preview.getUint32(4, headerEndian);
    return _Elem(tag, '', vl, offset + 8);
  }

  if (reader.remaining(offset) < 8) return null;
  final vr = String.fromCharCodes([preview.getUint8(4), preview.getUint8(5)]);
  if (_longVrs.contains(vr)) {
    if (reader.remaining(offset) < 12) {
      return null;
    }
    final vl = reader.view(offset, 12).getUint32(8, headerEndian);
    return _Elem(tag, vr, vl, offset + 12);
  }
  final vl = preview.getUint16(6, headerEndian);
  return _Elem(tag, vr, vl, offset + 8);
}

bool _isKnownSequence(int tag) {
  return tag == DicomTag.sharedFunctionalGroupsSequence ||
      tag == DicomTag.perFrameFunctionalGroupsSequence ||
      tag == DicomTag.pixelMeasuresSequence ||
      tag == DicomTag.dimensionIndexSequence ||
      tag == DicomTag.dimensionOrganizationSequence ||
      tag == DicomTag.opticalPathSequence ||
      tag == DicomTag.opticalPathIdentificationSequence ||
      tag == DicomTag.planePositionSlideSequence ||
      tag == DicomTag.frameContentSequence ||
      tag == DicomTag.frameVoiLutSequence ||
      tag == DicomTag.pixelValueTransformationSequence ||
      tag == DicomTag.illuminationColorCodeSequence ||
      tag == DicomTag.channelDescriptionCodeSequence ||
      tag == DicomTag.segmentSequence ||
      tag == DicomTag.segmentedPropertyCategoryCodeSequence ||
      tag == DicomTag.segmentedPropertyTypeCodeSequence ||
      tag == DicomTag.segmentIdentificationSequence ||
      tag == DicomTag.contentSequence ||
      tag == DicomTag.conceptNameCodeSequence ||
      tag == DicomTag.conceptCodeSequence ||
      tag == DicomTag.annotationGroupSequence69 ||
      tag == DicomTag.annotationGroupSequence6A ||
      tag == DicomTag.annotationPropertyCategoryCodeSequence6A ||
      tag == DicomTag.annotationPropertyTypeCodeSequence6A;
}

void _flattenSharedFunctionalGroup(Map<int, dynamic> target, Map<int, dynamic> group) {
  for (final entry in group.entries) {
    target[entry.key] = entry.value;
    if (entry.value is List) {
      for (final sub in entry.value) {
        if (sub is Map<int, dynamic>) {
          _flattenSharedFunctionalGroup(target, sub);
        }
      }
    }
  }
}

bool _shouldKeepValue(int tag, int vl) {
  if (vl <= 0 || vl == 0xFFFFFFFF) return false;
  if (tag == DicomTag.extendedOffsetTable ||
      tag == DicomTag.extendedOffsetTableLengths ||
      tag == DicomTag.encapsulatedDocument ||
      tag == DicomTag.pointCoordinatesData69 ||
      tag == DicomTag.pointCoordinatesData66 ||
      tag == DicomTag.doublePointCoordinatesData69 ||
      tag == DicomTag.doublePointCoordinatesData66 ||
      tag == DicomTag.pointsPerObject69 ||
      tag == DicomTag.longPrimitivePointIndexList ||
      tag == DicomTag.graphicData) {
    return vl <= _maxBulkValue;
  }
  return vl <= _maxInlineValue;
}

Future<({List<Map<int, dynamic>> items, int nextOffset})> _parseSequenceItems(
  _Reader reader,
  _OpenState state,
  int offset,
  int? end,
  int depth,
) async {
  if (depth > 12) {
    final next = end ?? await _skipUntil(reader, state, offset, 0xFFFEE0DD);
    return (items: const <Map<int, dynamic>>[], nextOffset: next);
  }
  final endian = state.inFileMeta ? Endian.little : state.endian;
  final items = <Map<int, dynamic>>[];

  while (offset + 8 <= reader.length && (end == null || offset < end)) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) break;
    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);

    if (tag == 0xFFFEE0DD) {
      offset += 8;
      break;
    }

    if (tag != 0xFFFEE000) {
      offset += 2;
      continue;
    }

    final itemLen = bd.getUint32(4, endian);
    final itemDataStart = offset + 8;
    final itemDataEnd = itemLen == 0xFFFFFFFF ? null : itemDataStart + itemLen;

    final itemTags = <int, dynamic>{};
    await _parseDataset(
      reader,
      state,
      itemDataStart,
      targetTags: itemTags,
      end: itemDataEnd,
      depth: depth,
      stopAt: itemLen == 0xFFFFFFFF ? 0xFFFEE00D : null,
    );

    items.add(itemTags);

    if (itemLen == 0xFFFFFFFF) {
      offset = await _skipUntil(reader, state, itemDataStart, 0xFFFEE00D);
    } else {
      offset = itemDataEnd!;
    }
  }

  return (items: items, nextOffset: end ?? offset);
}

Future<({Uint8List data, int nextOffset})> _readEncapsulatedStream(
  _Reader reader,
  Endian endian,
  int offset,
) async {
  final out = BytesBuilder(copy: false);
  var isFirst = true;
  while (offset + 8 <= reader.length) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) break;
    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);
    if (tag == 0xFFFEE0DD) {
      offset += 8;
      break;
    }
    if (tag != 0xFFFEE000) {
      break;
    }
    final len = bd.getUint32(4, endian);
    offset += 8;
    if (len > 0 && len != 0xFFFFFFFF) {
      if (isFirst) {
        isFirst = false;
        await reader.ensure(offset, math.min(len, 8));
        final headSlice = reader.slice(offset, math.min(len, 8));
        final isDocHeader = headSlice.isNotEmpty &&
            (headSlice[0] == 0x25 ||
             headSlice[0] == 0x3C ||
             headSlice[0] == 0x7B);
        if (isDocHeader) {
          await reader.ensure(offset, len);
          out.add(reader.slice(offset, len));
          offset += len;
          continue;
        }
        offset += len;
      } else {
        await reader.ensure(offset, len);
        final fragBytes = reader.slice(offset, len);
        out.add(fragBytes);
        offset += len;
      }
    } else {
      isFirst = false;
    }
  }
  return (data: out.takeBytes(), nextOffset: offset);
}

Future<int> _skipUndefinedSequence(_Reader reader, _OpenState state, int offset) async {
  while (offset + 8 <= reader.length) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) return offset;
    final endian = state.inFileMeta ? Endian.little : state.endian;
    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);
    if (tag == 0xFFFEE0DD) return offset + 8;
    if (tag != 0xFFFEE000) return offset;
    final itemLen = bd.getUint32(4, endian);
    if (itemLen == 0xFFFFFFFF) {
      offset = await _skipUntil(reader, state, offset + 8, 0xFFFEE00D);
    } else {
      offset += 8 + itemLen;
    }
  }
  return offset;
}

Future<int> _skipUntil(_Reader reader, _OpenState state, int offset, int delim) async {
  while (offset + 8 <= reader.length) {
    final headerNeed = math.min(12, reader.length - offset);
    if (headerNeed < 8) return offset;
    await reader.ensure(offset, headerNeed);
    if (reader.remaining(offset) < 8) return offset;
    final headerEndian = state.inFileMeta ? Endian.little : state.endian;
    final preview = reader.view(offset, math.min(12, reader.remaining(offset)));
    final group = preview.getUint16(0, headerEndian);
    final element = preview.getUint16(2, headerEndian);
    final tag = (group << 16) | element;
    if (tag == delim || tag == 0xFFFEE0DD || tag == 0xFFFEE00D) return offset + 8;
    if (tag == 0xFFFEE000) {
      final itemLen = preview.getUint32(4, headerEndian);
      if (itemLen == 0xFFFFFFFF) {
        offset = await _skipUntil(reader, state, offset + 8, 0xFFFEE00D);
      } else {
        offset += 8 + itemLen;
      }
      continue;
    }
    final elem = _decodeElement(reader, state, offset, preview, group, tag);
    if (elem == null) return offset;
    if (elem.vl == 0xFFFFFFFF) {
      offset = await _skipUndefinedSequence(reader, state, elem.dataOffset);
    } else {
      offset = elem.dataOffset + elem.vl;
    }
  }
  return offset;
}

Future<int> _parseDimensionIndexSequence(
  _Reader reader,
  _OpenState state,
  int offset,
  int vl,
) async {
  final endian = state.inFileMeta ? Endian.little : state.endian;
  final seqEnd = vl == 0xFFFFFFFF ? null : offset + vl;

  while (offset + 8 <= reader.length && (seqEnd == null || offset < seqEnd)) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) break;
    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);
    if (tag == 0xFFFEE0DD) {
      offset += 8;
      break;
    }
    if (tag != 0xFFFEE000) {
      offset += 2;
      continue;
    }
    final itemLen = bd.getUint32(4, endian);
    final itemStart = offset + 8;
    final itemEnd = itemLen == 0xFFFFFFFF ? null : itemStart + itemLen;

    int? pointer;
    int? groupPointer;
    String? label;

    var cur = itemStart;
    while (cur + 8 <= reader.length && (itemEnd == null || cur < itemEnd)) {
      await reader.ensure(cur, 12);
      if (reader.remaining(cur) < 8) break;
      final prev = reader.view(cur, math.min(12, reader.remaining(cur)));
      final g = prev.getUint16(0, endian);
      final e = prev.getUint16(2, endian);
      final t = (g << 16) | e;
      if (t == 0xFFFEE00D) {
        cur += 8;
        break;
      }
      if (t == 0xFFFEE0DD) break;
      final elem = _decodeElement(reader, state, cur, prev, g, t);
      if (elem == null) break;
      if (elem.vl == 0xFFFFFFFF) {
        cur = await _skipUndefinedSequence(reader, state, elem.dataOffset);
        continue;
      }
      if (elem.vl > 0 && elem.vl <= _maxInlineValue) {
        await reader.ensure(elem.dataOffset, elem.vl);
        if (reader.remaining(elem.dataOffset) >= elem.vl) {
          final bytes = Uint8List.fromList(reader.slice(elem.dataOffset, elem.vl));
          final val = _parseValue(t, elem.vr, bytes, endian);
          if (t == DicomTag.dimensionIndexPointer && val is int) {
            pointer = val;
          } else if (t == DicomTag.functionalGroupPointer && val is int) {
            groupPointer = val;
          } else if (t == DicomTag.dimensionDescriptionLabel) {
            label = val?.toString().trim();
          }
        }
      }
      cur = elem.dataOffset + elem.vl;
    }

    if (pointer != null || label != null) {
      state.dimensionIndices.add(
        DicomDimensionIndex(
          dimensionIndexPointer: pointer ?? 0,
          functionalGroupPointer: groupPointer,
          descriptionLabel: label,
        ),
      );
    }
    offset = itemEnd ?? cur;
  }

  return seqEnd ?? offset;
}

Future<int> _parseOpticalPathSequence(
  _Reader reader,
  _OpenState state,
  int offset,
  int vl,
) async {
  final endian = state.inFileMeta ? Endian.little : state.endian;
  final seqEnd = vl == 0xFFFFFFFF ? null : offset + vl;

  while (offset + 8 <= reader.length && (seqEnd == null || offset < seqEnd)) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) break;
    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);
    if (tag == 0xFFFEE0DD) {
      offset += 8;
      break;
    }
    if (tag != 0xFFFEE000) {
      offset += 2;
      continue;
    }
    final itemLen = bd.getUint32(4, endian);
    final itemStart = offset + 8;
    final itemEnd = itemLen == 0xFFFFFFFF ? null : itemStart + itemLen;

    final parsed = await _parseOpticalPathItem(reader, state, itemStart, itemEnd);
    final idx = state.opticalPaths.length;
    final id = (parsed.id != null && parsed.id!.isNotEmpty)
        ? parsed.id!
        : '${idx + 1}';
    final name = (parsed.description != null && parsed.description!.isNotEmpty)
        ? parsed.description!
        : (parsed.codeMeaning != null && parsed.codeMeaning!.isNotEmpty)
            ? parsed.codeMeaning!
            : id;
    final color = parsed.displayColor ??
        _inferMarkerColor(name, id, parsed.wavelength, parsed.codeMeaning);

    state.opticalPaths.add(
      DicomChannelInfo(
        index: idx,
        id: id,
        name: name,
        description: parsed.description,
        displayColor: color,
        illuminationWaveLength: parsed.wavelength,
      ),
    );

    offset = parsed.nextOffset;
  }

  return seqEnd ?? offset;
}

Future<({
  String? id,
  String? description,
  String? codeMeaning,
  double? wavelength,
  int? displayColor,
  int nextOffset,
})> _parseOpticalPathItem(
  _Reader reader,
  _OpenState state,
  int offset,
  int? itemEnd,
) async {
  String? id;
  String? description;
  String? codeMeaning;
  double? wavelength;
  int? displayColor;
  final endian = state.inFileMeta ? Endian.little : state.endian;

  while (offset + 8 <= reader.length && (itemEnd == null || offset < itemEnd)) {
    await reader.ensure(offset, 12);
    if (reader.remaining(offset) < 8) break;
    final prev = reader.view(offset, math.min(12, reader.remaining(offset)));
    final g = prev.getUint16(0, endian);
    final e = prev.getUint16(2, endian);
    final t = (g << 16) | e;
    if (t == 0xFFFEE00D) {
      return (
        id: id,
        description: description,
        codeMeaning: codeMeaning,
        wavelength: wavelength,
        displayColor: displayColor,
        nextOffset: offset + 8,
      );
    }
    if (t == 0xFFFEE0DD) {
      return (
        id: id,
        description: description,
        codeMeaning: codeMeaning,
        wavelength: wavelength,
        displayColor: displayColor,
        nextOffset: offset,
      );
    }
    if (t == 0xFFFEE000) {
      final len = prev.getUint32(4, endian);
      final nestedStart = offset + 8;
      final nestedEnd = len == 0xFFFFFFFF ? null : nestedStart + len;
      final nested = await _parseOpticalPathItem(reader, state, nestedStart, nestedEnd);
      id ??= nested.id;
      description ??= nested.description;
      codeMeaning ??= nested.codeMeaning;
      wavelength ??= nested.wavelength;
      displayColor ??= nested.displayColor;
      offset = nested.nextOffset;
      continue;
    }

    final elem = _decodeElement(reader, state, offset, prev, g, t);
    if (elem == null) break;

    final isSeq = elem.vr == 'SQ' ||
        elem.vl == 0xFFFFFFFF ||
        t == DicomTag.illuminationColorCodeSequence ||
        t == DicomTag.channelDescriptionCodeSequence;

    if (isSeq) {
      final seqEnd = elem.vl == 0xFFFFFFFF ? null : elem.dataOffset + elem.vl;
      var sub = elem.dataOffset;
      while (sub + 8 <= reader.length && (seqEnd == null || sub < seqEnd)) {
        await reader.ensure(sub, 8);
        if (reader.remaining(sub) < 8) break;
        final bd = reader.view(sub, 8);
        final subTag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);
        if (subTag == 0xFFFEE0DD) {
          sub += 8;
          break;
        }
        if (subTag != 0xFFFEE000) break;
        final subLen = bd.getUint32(4, endian);
        final subStart = sub + 8;
        final subEnd = subLen == 0xFFFFFFFF ? null : subStart + subLen;
        final nested = await _parseOpticalPathItem(reader, state, subStart, subEnd);
        id ??= nested.id;
        description ??= nested.description;
        codeMeaning ??= nested.codeMeaning;
        wavelength ??= nested.wavelength;
        displayColor ??= nested.displayColor;
        sub = nested.nextOffset;
      }
      offset = seqEnd ?? sub;
      continue;
    }

    if (elem.vl > 0 && elem.vl <= _maxInlineValue) {
      await reader.ensure(elem.dataOffset, elem.vl);
      if (reader.remaining(elem.dataOffset) >= elem.vl) {
        final bytes = Uint8List.fromList(reader.slice(elem.dataOffset, elem.vl));
        final val = _parseValue(t, elem.vr, bytes, endian);
        if (t == DicomTag.opticalPathIdentifier && val != null) {
          id = val.toString().trim();
        } else if (t == DicomTag.opticalPathDescription && val != null) {
          description = val.toString().trim();
        } else if (t == DicomTag.codeMeaning && val != null) {
          codeMeaning = val.toString().trim();
        } else if (t == DicomTag.illuminationWaveLength) {
          wavelength = _asDouble(val);
        } else if ((t == DicomTag.recommendedDisplayCielabValue ||
                t == DicomTag.segmentRecommendedDisplayCielabValue) &&
            val is List<int> &&
            val.length >= 3) {
          displayColor = _cieLabToRgb(val[0], val[1], val[2]);
        }
      }
    }

    offset = elem.dataOffset + elem.vl;
  }

  return (
    id: id,
    description: description,
    codeMeaning: codeMeaning,
    wavelength: wavelength,
    displayColor: displayColor,
    nextOffset: itemEnd ?? offset,
  );
}

Future<int> _parsePerFrameFunctionalGroups(
  _Reader reader,
  _OpenState state,
  int offset,
  int vl,
) async {
  final endian = state.inFileMeta ? Endian.little : state.endian;
  final seqEnd = vl == 0xFFFFFFFF ? null : offset + vl;
  final positions = <({int colPos, int rowPos})>[];
  final descriptors = <DicomFrameDescriptor>[];

  while (offset + 8 <= reader.length && (seqEnd == null || offset < seqEnd)) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) break;

    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);

    if (tag == 0xFFFEE0DD) {
      // Sequence delimitation item
      offset += 8;
      break;
    }
    if (tag != 0xFFFEE000) {
      // Unexpected tag, try to advance
      offset += 2;
      continue;
    }

    final itemLen = bd.getUint32(4, endian);
    final itemDataStart = offset + 8;
    final itemEnd = itemLen == 0xFFFFFFFF ? null : itemDataStart + itemLen;

    final parsed = await _parseFrameItem(reader, state, itemDataStart, itemEnd);
    if (parsed.colPos != null && parsed.rowPos != null) {
      positions.add((colPos: parsed.colPos!, rowPos: parsed.rowPos!));
    }
    descriptors.add(
      DicomFrameDescriptor(
        colPos: parsed.colPos,
        rowPos: parsed.rowPos,
        opticalPathId: parsed.opticalPathId,
        dimensionIndexValues: parsed.dimensionIndexValues,
        inStackPositionNumber: parsed.inStackPositionNumber,
        temporalPositionIndex: parsed.temporalPositionIndex,
        zOffset: parsed.zOffset,
        windowCenter: parsed.windowCenter,
        windowWidth: parsed.windowWidth,
        rescaleSlope: parsed.rescaleSlope,
        rescaleIntercept: parsed.rescaleIntercept,
        segmentNumber: parsed.segmentNumber,
      ),
    );
    offset = parsed.nextOffset;
  }

  state.perFramePositions = positions;
  state.perFrameDescriptors = descriptors;
  return seqEnd ?? offset;
}

class _FrameItemData {
  int? colPos;
  int? rowPos;
  String? opticalPathId;
  List<int>? dimensionIndexValues;
  int? inStackPositionNumber;
  int? temporalPositionIndex;
  double? zOffset;
  double? windowCenter;
  double? windowWidth;
  double? rescaleSlope;
  double? rescaleIntercept;
  int? segmentNumber;
  int nextOffset;

  _FrameItemData({required this.nextOffset});

  void mergeFrom(_FrameItemData other) {
    colPos ??= other.colPos;
    rowPos ??= other.rowPos;
    opticalPathId ??= other.opticalPathId;
    dimensionIndexValues ??= other.dimensionIndexValues;
    inStackPositionNumber ??= other.inStackPositionNumber;
    temporalPositionIndex ??= other.temporalPositionIndex;
    zOffset ??= other.zOffset;
    windowCenter ??= other.windowCenter;
    windowWidth ??= other.windowWidth;
    rescaleSlope ??= other.rescaleSlope;
    rescaleIntercept ??= other.rescaleIntercept;
    segmentNumber ??= other.segmentNumber;
  }
}

Future<_FrameItemData> _parseFrameItem(
  _Reader reader,
  _OpenState state,
  int offset,
  int? itemEnd,
) async {
  final out = _FrameItemData(nextOffset: itemEnd ?? offset);
  final endian = state.inFileMeta ? Endian.little : state.endian;

  while (offset + 8 <= reader.length && (itemEnd == null || offset < itemEnd)) {
    await reader.ensure(offset, 12);
    if (reader.remaining(offset) < 8) break;

    final preview = reader.view(offset, math.min(12, reader.remaining(offset)));
    final group = preview.getUint16(0, endian);
    final element = preview.getUint16(2, endian);
    final tag = (group << 16) | element;

    if (tag == 0xFFFEE00D) {
      // Item delimitation item
      out.nextOffset = offset + 8;
      return out;
    }
    if (tag == 0xFFFEE0DD) {
      // Sequence delimitation item
      out.nextOffset = offset;
      return out;
    }
    if (tag == 0xFFFEE000) {
      // Nested item inside sequence
      final itemLen = preview.getUint32(4, endian);
      final nestedStart = offset + 8;
      final nestedEnd = itemLen == 0xFFFFFFFF ? null : nestedStart + itemLen;
      final res = await _parseFrameItem(reader, state, nestedStart, nestedEnd);
      out.mergeFrom(res);
      offset = res.nextOffset;
      continue;
    }

    final elem = _decodeElement(reader, state, offset, preview, group, tag);
    if (elem == null) break;

    if (tag == DicomTag.columnPositionInTotalImagePixelMatrix) {
      await reader.ensure(elem.dataOffset, 4);
      if (reader.remaining(elem.dataOffset) >= 4) {
        out.colPos = reader.view(elem.dataOffset, 4).getInt32(0, endian);
      }
      offset = elem.dataOffset + elem.vl;
      continue;
    }

    if (tag == DicomTag.rowPositionInTotalImagePixelMatrix) {
      await reader.ensure(elem.dataOffset, 4);
      if (reader.remaining(elem.dataOffset) >= 4) {
        out.rowPos = reader.view(elem.dataOffset, 4).getInt32(0, endian);
      }
      offset = elem.dataOffset + elem.vl;
      continue;
    }

    // Check if element is a sequence or contains nested items
    bool isSequence = elem.vr == 'SQ' ||
        elem.vl == 0xFFFFFFFF ||
        tag == DicomTag.planePositionSlideSequence ||
        tag == DicomTag.frameContentSequence ||
        tag == DicomTag.opticalPathIdentificationSequence ||
        tag == DicomTag.frameVoiLutSequence ||
        tag == DicomTag.pixelValueTransformationSequence ||
        _isKnownSequence(tag);

    if (!isSequence && !state.isExplicitVr && elem.vl >= 8) {
      await reader.ensure(elem.dataOffset, 4);
      if (reader.remaining(elem.dataOffset) >= 4) {
        final nextG = reader.view(elem.dataOffset, 4).getUint16(0, endian);
        final nextE = reader.view(elem.dataOffset, 4).getUint16(2, endian);
        if (nextG == 0xFFFE && nextE == 0xE000) {
          isSequence = true;
        }
      }
    }

    if (isSequence) {
      final seqEnd = elem.vl == 0xFFFFFFFF ? null : elem.dataOffset + elem.vl;
      final res = await _parseSequenceForPositions(reader, state, elem.dataOffset, seqEnd);
      out.mergeFrom(res);
      offset = res.nextOffset;
      continue;
    }

    if (elem.vl > 0 &&
        elem.vl <= 1024 &&
        (tag == DicomTag.opticalPathIdentifier ||
            tag == DicomTag.dimensionIndexValues ||
            tag == DicomTag.inStackPositionNumber ||
            tag == DicomTag.temporalPositionIndex ||
            tag == DicomTag.zOffsetInSlideCoordinateSystem ||
            tag == DicomTag.sliceLocation ||
            tag == DicomTag.windowCenter ||
            tag == DicomTag.windowWidth ||
            tag == DicomTag.rescaleSlope ||
            tag == DicomTag.rescaleIntercept ||
            tag == DicomTag.referencedSegmentNumber)) {
      await reader.ensure(elem.dataOffset, elem.vl);
      if (reader.remaining(elem.dataOffset) >= elem.vl) {
        final bytes = Uint8List.fromList(reader.slice(elem.dataOffset, elem.vl));
        final val = _parseValue(tag, elem.vr, bytes, endian);
        if (tag == DicomTag.referencedSegmentNumber) {
          out.segmentNumber = _asInt(val);
        } else if (tag == DicomTag.opticalPathIdentifier && val != null) {
          out.opticalPathId = val.toString().trim();
        } else if (tag == DicomTag.dimensionIndexValues) {
          if (val is List<int>) {
            out.dimensionIndexValues = val;
          } else if (val is int) {
            out.dimensionIndexValues = [val];
          }
        } else if (tag == DicomTag.inStackPositionNumber) {
          out.inStackPositionNumber = _asInt(val);
        } else if (tag == DicomTag.temporalPositionIndex) {
          out.temporalPositionIndex = _asInt(val);
        } else if (tag == DicomTag.zOffsetInSlideCoordinateSystem ||
            tag == DicomTag.sliceLocation) {
          out.zOffset ??= _asDouble(val);
        } else if (tag == DicomTag.windowCenter) {
          out.windowCenter = _asDouble(val);
        } else if (tag == DicomTag.windowWidth) {
          out.windowWidth = _asDouble(val);
        } else if (tag == DicomTag.rescaleSlope) {
          out.rescaleSlope = _asDouble(val);
        } else if (tag == DicomTag.rescaleIntercept) {
          out.rescaleIntercept = _asDouble(val);
        }
      }
    }

    offset = elem.dataOffset + elem.vl;
  }

  out.nextOffset = itemEnd ?? offset;
  return out;
}

Future<_FrameItemData> _parseSequenceForPositions(
  _Reader reader,
  _OpenState state,
  int offset,
  int? seqEnd,
) async {
  final out = _FrameItemData(nextOffset: seqEnd ?? offset);
  final endian = state.inFileMeta ? Endian.little : state.endian;

  while (offset + 8 <= reader.length && (seqEnd == null || offset < seqEnd)) {
    await reader.ensure(offset, 8);
    if (reader.remaining(offset) < 8) break;

    final bd = reader.view(offset, 8);
    final tag = (bd.getUint16(0, endian) << 16) | bd.getUint16(2, endian);

    if (tag == 0xFFFEE0DD) {
      // Sequence delimitation item
      out.nextOffset = offset + 8;
      return out;
    }
    if (tag != 0xFFFEE000) {
      // Non-item tag inside sequence
      break;
    }

    final itemLen = bd.getUint32(4, endian);
    final itemDataStart = offset + 8;
    final itemEnd = itemLen == 0xFFFFFFFF ? null : itemDataStart + itemLen;

    final res = await _parseFrameItem(reader, state, itemDataStart, itemEnd);
    out.mergeFrom(res);
    offset = res.nextOffset;
  }

  out.nextOffset = seqEnd ?? offset;
  return out;
}

Future<void> _readPixelData(_Reader reader, _OpenState state, _Elem elem) async {
  if (elem.vl != 0xFFFFFFFF) {
    state.pixelDataLength = elem.vl;
    state.firstFragmentOffset = elem.dataOffset;
    return;
  }

  state.isEncapsulated = true;
  state.botItemOffset = elem.dataOffset;
  await reader.ensure(elem.dataOffset, 8);
  if (reader.remaining(elem.dataOffset) < 8) return;
  final bot = reader.view(elem.dataOffset, 8);
  final group = bot.getUint16(0, state.endian);
  final element = bot.getUint16(2, state.endian);
  if (group != 0xFFFE || element != 0xE000) return;
  final botLen = bot.getUint32(4, state.endian);
  if (botLen != 0 && botLen != 0xFFFFFFFF) {
    await reader.ensure(elem.dataOffset + 8, botLen);
    if (reader.remaining(elem.dataOffset + 8) < botLen) return;
    final bytes = reader.slice(elem.dataOffset + 8, botLen);
    final count = botLen ~/ 4;
    final table = Uint32List(count);
    final bd = ByteData.sublistView(bytes);
    for (var i = 0; i < count; i++) {
      table[i] = bd.getUint32(i * 4, state.endian);
    }
    state.basicOffsetTable = table;
  }
  final tableBytes = botLen == 0xFFFFFFFF ? 0 : botLen;
  state.firstFragmentOffset = elem.dataOffset + 8 + tableBytes;
}

Future<int> _resolveExtendedOffsetBase(_Reader reader, _OpenState state) async {
  if (!state.isEncapsulated || state.extendedOffsetTable.isEmpty || state.botItemOffset <= 0) {
    return state.firstFragmentOffset;
  }
  final first = state.extendedOffsetTable[0];
  final standard = state.botItemOffset + first;
  final legacy = state.firstFragmentOffset + first;
  final standardOk = standard != state.botItemOffset && await _isFragmentItem(reader, standard, state.endian);
  if (standardOk) return state.botItemOffset;
  if (await _isFragmentItem(reader, legacy, state.endian)) return state.firstFragmentOffset;
  if (await _isFragmentItem(reader, standard, state.endian)) return state.botItemOffset;
  return state.firstFragmentOffset;
}

Future<bool> _isFragmentItem(_Reader reader, int offset, Endian endian) async {
  if (offset < 0 || offset + 8 > reader.length) return false;
  await reader.ensure(offset, 8);
  if (reader.remaining(offset) < 8) return false;
  final bd = reader.view(offset, 8);
  return bd.getUint16(0, endian) == 0xFFFE && bd.getUint16(2, endian) == 0xE000;
}

String _inferVrForTag(int tag) {
  switch (tag) {
    case DicomTag.dimensionIndexPointer:
    case DicomTag.functionalGroupPointer:
      return 'AT';
    case DicomTag.rows:
    case DicomTag.columns:
    case DicomTag.samplesPerPixel:
    case DicomTag.planarConfiguration:
    case DicomTag.bitsAllocated:
    case DicomTag.bitsStored:
    case DicomTag.highBit:
    case DicomTag.pixelRepresentation:
    case DicomTag.smallestImagePixelValue:
    case DicomTag.largestImagePixelValue:
    case DicomTag.inConcatenationNumber:
    case DicomTag.inConcatenationTotalNumber:
    case DicomTag.recommendedDisplayCielabValue:
    case DicomTag.segmentRecommendedDisplayCielabValue:
    case DicomTag.segmentNumber:
    case DicomTag.referencedSegmentNumber:
    case DicomTag.recommendedDisplayRgbValue:
    case DicomTag.annotationGroupNumber69:
    case DicomTag.recommendedDisplayCielabValue69:
    case DicomTag.recommendedDisplayCielabValue6A:
    case DicomTag.recommendedDisplayRgbValue69:
      return 'US';
    case DicomTag.annotationGroupNumber6A:
      return 'UL';
    case DicomTag.mimeTypeOfEncapsulatedDocument:
    case DicomTag.segmentLabel:
    case DicomTag.segmentAlgorithmName:
    case DicomTag.algorithmName:
    case DicomTag.algorithmVersion:
    case DicomTag.annotationGroupLabel69:
    case DicomTag.annotationGroupLabel6A:
      return 'LO';
    case DicomTag.encapsulatedDocumentTitle:
    case DicomTag.segmentDescription:
      return 'ST';
    case DicomTag.textValue:
    case DicomTag.annotationGroupDescription69:
    case DicomTag.annotationGroupDescription6A:
      return 'UT';
    case DicomTag.segmentationType:
    case DicomTag.segmentAlgorithmType:
    case DicomTag.relationshipType:
    case DicomTag.valueType:
    case DicomTag.graphicType:
    case DicomTag.completionFlag:
    case DicomTag.verificationFlag:
      return 'CS';
    case DicomTag.instanceCreationDate:
    case DicomTag.contentDate:
      return 'DA';
    case DicomTag.instanceCreationTime:
    case DicomTag.contentTime:
      return 'TM';
    case DicomTag.acquisitionDateTime:
    case DicomTag.verificationDateTime:
    case DicomTag.observationDateTime:
      return 'DT';
    case DicomTag.encapsulatedDocument:
      return 'OB';
    case DicomTag.pointCoordinatesData69:
    case DicomTag.pointCoordinatesData66:
      return 'OF';
    case DicomTag.doublePointCoordinatesData69:
    case DicomTag.doublePointCoordinatesData66:
      return 'OD';
    case DicomTag.pointsPerObject69:
    case DicomTag.longPrimitivePointIndexList:
      return 'OL';
    case DicomTag.graphicData:
      return 'FL';
    case DicomTag.fileMetaInformationGroupLength:
    case DicomTag.totalPixelMatrixColumns:
    case DicomTag.totalPixelMatrixRows:
    case DicomTag.totalPixelMatrixFocalPlanes:
    case DicomTag.inStackPositionNumber:
    case DicomTag.temporalPositionIndex:
    case DicomTag.dimensionIndexValues:
    case DicomTag.concatenationFrameOffsetNumber:
      return 'UL';
    case DicomTag.columnPositionInTotalImagePixelMatrix:
    case DicomTag.rowPositionInTotalImagePixelMatrix:
      return 'SL';
    case DicomTag.numberOfFrames:
    case DicomTag.instanceNumber:
      return 'IS';
    case DicomTag.pixelSpacing:
    case DicomTag.windowCenter:
    case DicomTag.windowWidth:
    case DicomTag.rescaleIntercept:
    case DicomTag.rescaleSlope:
    case DicomTag.zOffsetInSlideCoordinateSystem:
    case DicomTag.sliceLocation:
      return 'DS';
    case DicomTag.illuminationWaveLength:
    case DicomTag.imagedVolumeWidth:
    case DicomTag.imagedVolumeHeight:
    case DicomTag.imagedVolumeDepth:
      return 'FL';
    case DicomTag.transferSyntaxUid:
    case DicomTag.sopClassUid:
    case DicomTag.sopInstanceUid:
    case DicomTag.studyInstanceUid:
    case DicomTag.seriesInstanceUid:
    case DicomTag.concatenationUid:
    case DicomTag.dimensionOrganizationUid:
      return 'UI';
    case DicomTag.imageType:
    case DicomTag.photometricInterpretation:
    case DicomTag.dimensionOrganizationType:
    case DicomTag.sliceProgressionDirection:
    case DicomTag.contentLabel:
    case DicomTag.opticalPathIdentifier:
    case DicomTag.stackId:
    case DicomTag.codeValue:
    case DicomTag.codeMeaning:
    case DicomTag.seriesDescription:
    case DicomTag.dimensionDescriptionLabel:
    case DicomTag.opticalPathDescription:
    case DicomTag.contentDescription:
    case DicomTag.imageComments:
    case DicomTag.windowCenterWidthExplanation:
      return 'LO';
    default:
      return '';
  }
}

dynamic _parseValue(int tag, String vr, Uint8List bytes, Endian endian) {
  final effectiveVr = vr.isNotEmpty ? vr : _inferVrForTag(tag);
  if (tag == DicomTag.extendedOffsetTable ||
      tag == DicomTag.extendedOffsetTableLengths ||
      effectiveVr == 'OV' ||
      effectiveVr == 'UV') {
    return _readUint64List(bytes, endian);
  }
  if (tag == DicomTag.dimensionIndexValues) {
    final bd = ByteData.sublistView(bytes);
    final count = bytes.length ~/ 4;
    if (count <= 0) return const <int>[];
    return [for (var i = 0; i < count; i++) bd.getUint32(i * 4, endian)];
  }
  if (tag == DicomTag.recommendedDisplayCielabValue ||
      tag == DicomTag.segmentRecommendedDisplayCielabValue ||
      tag == DicomTag.recommendedDisplayCielabValue69 ||
      tag == DicomTag.recommendedDisplayCielabValue6A ||
      tag == DicomTag.recommendedDisplayRgbValue ||
      tag == DicomTag.recommendedDisplayRgbValue69) {
    final bd = ByteData.sublistView(bytes);
    final count = bytes.length ~/ 2;
    if (count <= 0) return const <int>[];
    return [for (var i = 0; i < count; i++) bd.getUint16(i * 2, endian)];
  }
  if (effectiveVr == 'OF' ||
      tag == DicomTag.pointCoordinatesData69 ||
      tag == DicomTag.pointCoordinatesData66) {
    final count = bytes.length ~/ 4;
    final bd = ByteData.sublistView(bytes);
    final list = Float64List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getFloat32(i * 4, endian);
    }
    return list;
  }
  if (effectiveVr == 'OD' ||
      tag == DicomTag.doublePointCoordinatesData69 ||
      tag == DicomTag.doublePointCoordinatesData66) {
    final count = bytes.length ~/ 8;
    final bd = ByteData.sublistView(bytes);
    final list = Float64List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getFloat64(i * 8, endian);
    }
    return list;
  }
  if (effectiveVr == 'OL' ||
      tag == DicomTag.pointsPerObject69 ||
      tag == DicomTag.longPrimitivePointIndexList) {
    final count = bytes.length ~/ 4;
    final bd = ByteData.sublistView(bytes);
    final list = Uint32List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getUint32(i * 4, endian);
    }
    return list;
  }
  if (effectiveVr == 'AT') {
    if (bytes.length >= 4) {
      final bd = ByteData.sublistView(bytes);
      final g = bd.getUint16(0, endian);
      final e = bd.getUint16(2, endian);
      return (g << 16) | e;
    }
    return 0;
  }
  if (effectiveVr == 'UI' ||
      effectiveVr == 'SH' ||
      effectiveVr == 'LO' ||
      effectiveVr == 'CS' ||
      effectiveVr == 'PN' ||
      effectiveVr == 'IS' ||
      effectiveVr == 'DS' ||
      effectiveVr == 'AS' ||
      effectiveVr == 'LT' ||
      effectiveVr == 'ST' ||
      effectiveVr == 'UT' ||
      effectiveVr == 'DA' ||
      effectiveVr == 'TM' ||
      effectiveVr == 'DT' ||
      effectiveVr == 'UR' ||
      effectiveVr == 'UC') {
    final text = String.fromCharCodes(bytes).replaceAll('\x00', '').trim();
    if (effectiveVr == 'IS' || effectiveVr == 'DS') {
      final parts = text.split('\\').map((part) => part.trim()).toList();
      if (parts.length == 1) {
        return effectiveVr == 'IS'
            ? int.tryParse(parts[0])
            : double.tryParse(parts[0]);
      }
      return parts
          .map((part) =>
              effectiveVr == 'IS' ? int.tryParse(part) : double.tryParse(part))
          .toList();
    }
    final parts = text.split('\\');
    if (parts.length > 1) return parts;
    return text;
  }
  if (effectiveVr == 'US' ||
      effectiveVr == 'UL' ||
      effectiveVr == 'SS' ||
      effectiveVr == 'SL') {
    final bd = ByteData.sublistView(bytes);
    if (bytes.length >= 4 && (effectiveVr == 'UL' || effectiveVr == 'SL')) {
      return effectiveVr == 'SL'
          ? bd.getInt32(0, endian)
          : bd.getUint32(0, endian);
    }
    if (bytes.length >= 2) {
      return effectiveVr == 'SS'
          ? bd.getInt16(0, endian)
          : bd.getUint16(0, endian);
    }
  }
  if (effectiveVr == 'SV') {
    final bd = ByteData.sublistView(bytes);
    if (bytes.length == 8) return bd.getInt64(0, endian);
    final count = bytes.length ~/ 8;
    return [for (var i = 0; i < count; i++) bd.getInt64(i * 8, endian)];
  }
  if (effectiveVr == 'FL') {
    if (bytes.length == 4) return ByteData.sublistView(bytes).getFloat32(0, endian);
    final count = bytes.length ~/ 4;
    final bd = ByteData.sublistView(bytes);
    final list = Float64List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getFloat32(i * 4, endian);
    }
    return list;
  }
  if (effectiveVr == 'FD') {
    if (bytes.length == 8) return ByteData.sublistView(bytes).getFloat64(0, endian);
    final count = bytes.length ~/ 8;
    final bd = ByteData.sublistView(bytes);
    final list = Float64List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getFloat64(i * 8, endian);
    }
    return list;
  }
  return bytes;
}

int? _asInt(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is List && value.isNotEmpty) return _asInt(value.first);
  return int.tryParse(value.toString().trim());
}

double? _asDouble(dynamic value) {
  if (value == null) return null;
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is List && value.isNotEmpty) return _asDouble(value.first);
  return double.tryParse(value.toString().trim());
}

int cielabToRgb(int lU16, int aU16, int bU16) => _cieLabToRgb(lU16, aU16, bU16);
int cielabToArgb(int lU16, int aU16, int bU16) => 0xFF000000 | _cieLabToRgb(lU16, aU16, bU16);

int _cieLabToRgb(int lU16, int aU16, int bU16) {
  final l = lU16 * 100.0 / 65535.0;
  final a = (aU16 - 32768) * 255.0 / 65535.0;
  final b = (bU16 - 32768) * 255.0 / 65535.0;

  final fy = (l + 16.0) / 116.0;
  final fx = a / 500.0 + fy;
  final fz = fy - b / 200.0;

  double invF(double t) {
    const delta = 6.0 / 29.0;
    return t > delta ? t * t * t : 3.0 * delta * delta * (t - 4.0 / 29.0);
  }

  final x = 0.95047 * invF(fx);
  final y = 1.00000 * invF(fy);
  final z = 1.08883 * invF(fz);

  final rl = 3.2406 * x - 1.5372 * y - 0.4986 * z;
  final gl = -0.9689 * x + 1.8758 * y + 0.0415 * z;
  final bl = 0.0557 * x - 0.2040 * y + 1.0570 * z;

  int gamma8(double c) {
    if (c <= 0.0) return 0;
    final s = c <= 0.0031308 ? 12.92 * c : 1.055 * math.pow(c, 1.0 / 2.4) - 0.055;
    return (s * 255.0).round().clamp(0, 255);
  }

  return (gamma8(rl) << 16) | (gamma8(gl) << 8) | gamma8(bl);
}

int? _inferMarkerColor(
  String name,
  String id,
  double? wavelength,
  String? codeMeaning,
) {
  final combined = '${name.toLowerCase()} ${id.toLowerCase()} ${codeMeaning?.toLowerCase() ?? ''}';
  if (combined.contains('dapi') ||
      combined.contains('hoechst') ||
      combined.contains('blue') ||
      combined.startsWith('dna')) {
    return 0x0000FF;
  }
  if (combined.contains('green') ||
      combined.contains('fitc') ||
      combined.contains('alexa 488') ||
      combined.contains('af488')) {
    return 0x00FF00;
  }
  if (combined.contains('red') ||
      combined.contains('cy5') ||
      combined.contains('alexa 647') ||
      combined.contains('af647')) {
    return 0xFF0000;
  }
  if (combined.contains('cyan')) return 0x00FFFF;
  if (combined.contains('magenta') || combined.contains('cy3') || combined.contains('af555')) {
    return 0xFF00FF;
  }
  if (combined.contains('yellow')) return 0xFFFF00;

  if (wavelength != null && wavelength > 0) {
    if (wavelength < 490) return 0x0000FF;
    if (wavelength < 540) return 0x00FF00;
    if (wavelength < 590) return 0xFFFF00;
    if (wavelength < 630) return 0xFF8000;
    return 0xFF0000;
  }
  return null;
}

Uint64List _readUint64List(Uint8List bytes, Endian endian) {
  final count = bytes.length ~/ 8;
  final out = Uint64List(count);
  final bd = ByteData.sublistView(bytes);
  for (var i = 0; i < count; i++) {
    out[i] = bd.getUint64(i * 8, endian);
  }
  return out;
}

/// Basic metadata for a DICOM WSI instance.
class DicomMetadata {
  final String sopClassUid;
  final String sopInstanceUid;
  final String studyInstanceUid;
  final String seriesInstanceUid;
  final List<String> imageType;
  final int rows;
  final int columns;
  final int numberOfFrames;
  final int totalPixelMatrixColumns;
  final int totalPixelMatrixRows;
  final int totalPixelMatrixFocalPlanes;
  final String transferSyntax;
  final List<({int colPos, int rowPos})>? perFramePositions;
  final List<DicomDimensionIndex> dimensionIndices;
  final List<DicomChannelInfo> opticalPaths;
  final List<DicomFrameDescriptor>? perFrameDescriptors;
  final int bitsAllocated;
  final int bitsStored;
  final int highBit;
  final int pixelRepresentation;
  final int samplesPerPixel;
  final String photometricInterpretation;
  final double? windowCenter;
  final double? windowWidth;
  final double rescaleSlope;
  final double rescaleIntercept;
  final String? sharedOpticalPathId;
  final String? seriesDescription;
  final String? contentLabel;
  final int? instanceNumber;
  final int? inConcatenationNumber;
  final int? concatenationFrameOffsetNumber;
  final int? sharedInStackPositionNumber;
  final double? sharedZOffset;

  String get type {
    if (imageType.contains('VOLUME')) return 'level';
    if (imageType.contains('LABEL')) return 'label';
    if (imageType.contains('OVERVIEW')) return 'macro';
    if (imageType.contains('THUMBNAIL')) return 'thumbnail';
    return 'other';
  }

  DicomMetadata({
    required this.sopClassUid,
    required this.sopInstanceUid,
    required this.studyInstanceUid,
    required this.seriesInstanceUid,
    required this.imageType,
    required this.rows,
    required this.columns,
    required this.numberOfFrames,
    required this.totalPixelMatrixColumns,
    required this.totalPixelMatrixRows,
    required this.transferSyntax,
    this.perFramePositions,
    this.totalPixelMatrixFocalPlanes = 1,
    this.dimensionIndices = const [],
    this.opticalPaths = const [],
    this.perFrameDescriptors,
    this.bitsAllocated = 8,
    this.bitsStored = 8,
    int? highBit,
    this.pixelRepresentation = 0,
    this.samplesPerPixel = 1,
    this.photometricInterpretation = 'MONOCHROME2',
    this.windowCenter,
    this.windowWidth,
    this.rescaleSlope = 1.0,
    this.rescaleIntercept = 0.0,
    this.sharedOpticalPathId,
    this.seriesDescription,
    this.contentLabel,
    this.instanceNumber,
    this.inConcatenationNumber,
    this.concatenationFrameOffsetNumber,
    this.sharedInStackPositionNumber,
    this.sharedZOffset,
  }) : highBit = highBit ?? (bitsStored > 0 ? bitsStored - 1 : 7);

  @override
  String toString() =>
      'DicomMetadata(type: $type, frames: $numberOfFrames, matrix: ${totalPixelMatrixColumns}x$totalPixelMatrixRows, tile: ${columns}x$rows)';
}

Future<DicomMetadata?> readDicomMetadata(DicomFile dicom) async {
  try {
    final sopClass = dicom.tags[DicomTag.sopClassUid]?.toString() ?? '';
    final sopInst = dicom.tags[DicomTag.sopInstanceUid]?.toString() ?? '';
    final studyUid = dicom.tags[DicomTag.studyInstanceUid]?.toString() ?? '';
    final seriesUid = dicom.tags[DicomTag.seriesInstanceUid]?.toString() ?? '';

    final imgTypeRaw = dicom.tags[DicomTag.imageType];
    List<String> imgType = [];
    if (imgTypeRaw is String) {
      imgType = [imgTypeRaw];
    } else if (imgTypeRaw is List) {
      imgType = imgTypeRaw.map((entry) => entry.toString()).toList();
    }

    final rows = _asInt(dicom.tags[DicomTag.rows]) ?? 0;
    final columns = _asInt(dicom.tags[DicomTag.columns]) ?? 0;
    final numFrames = _asInt(dicom.tags[DicomTag.numberOfFrames]) ?? 1;
    final totalCols = _asInt(dicom.tags[DicomTag.totalPixelMatrixColumns]) ?? columns;
    final totalRows = _asInt(dicom.tags[DicomTag.totalPixelMatrixRows]) ?? rows;
    final totalFocalPlanes =
        _asInt(dicom.tags[DicomTag.totalPixelMatrixFocalPlanes]) ?? 1;

    final bitsAlloc = _asInt(dicom.tags[DicomTag.bitsAllocated]) ?? 8;
    final bitsStored = _asInt(dicom.tags[DicomTag.bitsStored]) ?? bitsAlloc;
    final highBit = _asInt(dicom.tags[DicomTag.highBit]) ?? (bitsStored - 1);
    final pixelRep = _asInt(dicom.tags[DicomTag.pixelRepresentation]) ?? 0;
    final samples = _asInt(dicom.tags[DicomTag.samplesPerPixel]) ?? 1;
    final photoInterp =
        dicom.tags[DicomTag.photometricInterpretation]?.toString().trim() ??
            (samples >= 3 ? 'RGB' : 'MONOCHROME2');

    var winCenter = _asDouble(dicom.tags[DicomTag.windowCenter]);
    var winWidth = _asDouble(dicom.tags[DicomTag.windowWidth]);
    if (winCenter == null || winWidth == null) {
      final minPix = _asDouble(dicom.tags[DicomTag.smallestImagePixelValue]);
      final maxPix = _asDouble(dicom.tags[DicomTag.largestImagePixelValue]);
      if (minPix != null && maxPix != null && maxPix > minPix) {
        winCenter ??= (minPix + maxPix) * 0.5;
        winWidth ??= maxPix - minPix;
      }
    }

    final slope = _asDouble(dicom.tags[DicomTag.rescaleSlope]) ?? 1.0;
    final intercept = _asDouble(dicom.tags[DicomTag.rescaleIntercept]) ?? 0.0;
    final sharedOptId =
        dicom.tags[DicomTag.opticalPathIdentifier]?.toString().trim();
    final seriesDesc =
        dicom.tags[DicomTag.seriesDescription]?.toString().trim() ??
            dicom.tags[DicomTag.contentDescription]?.toString().trim() ??
            dicom.tags[DicomTag.imageComments]?.toString().trim();
    final contentLabel =
        dicom.tags[DicomTag.contentLabel]?.toString().trim();
    final instanceNum = _asInt(dicom.tags[DicomTag.instanceNumber]);
    final inConcatNum = _asInt(dicom.tags[DicomTag.inConcatenationNumber]);
    final concatFrameOffset =
        _asInt(dicom.tags[DicomTag.concatenationFrameOffsetNumber]);
    final sharedStackPos = _asInt(dicom.tags[DicomTag.inStackPositionNumber]);
    final sharedZ = _asDouble(dicom.tags[DicomTag.zOffsetInSlideCoordinateSystem]) ??
        _asDouble(dicom.tags[DicomTag.sliceLocation]);

    final opticalPaths = <DicomChannelInfo>[
      for (final op in dicom.opticalPaths)
        op.copyWith(
          windowCenter: op.windowCenter ?? winCenter,
          windowWidth: op.windowWidth ?? winWidth,
        ),
    ];

    return DicomMetadata(
      sopClassUid: sopClass,
      sopInstanceUid: sopInst,
      studyInstanceUid: studyUid,
      seriesInstanceUid: seriesUid,
      imageType: imgType,
      rows: rows,
      columns: columns,
      numberOfFrames: numFrames,
      totalPixelMatrixColumns: totalCols,
      totalPixelMatrixRows: totalRows,
      totalPixelMatrixFocalPlanes: totalFocalPlanes < 1 ? 1 : totalFocalPlanes,
      transferSyntax: dicom.transferSyntax,
      perFramePositions: dicom.perFramePositions,
      dimensionIndices: dicom.dimensionIndices,
      opticalPaths: opticalPaths,
      perFrameDescriptors: dicom.perFrameDescriptors,
      bitsAllocated: bitsAlloc,
      bitsStored: bitsStored,
      highBit: highBit,
      pixelRepresentation: pixelRep,
      samplesPerPixel: samples,
      photometricInterpretation: photoInterp,
      windowCenter: winCenter,
      windowWidth: winWidth,
      rescaleSlope: slope,
      rescaleIntercept: intercept,
      sharedOpticalPathId:
          (sharedOptId != null && sharedOptId.isNotEmpty) ? sharedOptId : null,
      seriesDescription:
          (seriesDesc != null && seriesDesc.isNotEmpty) ? seriesDesc : null,
      contentLabel:
          (contentLabel != null && contentLabel.isNotEmpty) ? contentLabel : null,
      instanceNumber: instanceNum,
      inConcatenationNumber: inConcatNum,
      concatenationFrameOffsetNumber: concatFrameOffset,
      sharedInStackPositionNumber: sharedStackPos,
      sharedZOffset: sharedZ,
    );
  } catch (_) {
    return null;
  }
}

/// Computes an automatic Window Center / Window Width from 16-bit grayscale samples.
DicomWindowLevel computeAutoWindowLevel16Bit(
  Uint8List bytes, {
  Endian endian = Endian.little,
  int bitsStored = 16,
  int highBit = 15,
  bool isSigned = false,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
}) {
  final sampleCount = bytes.length ~/ 2;
  if (sampleCount <= 0) {
    final maxDefault = ((1 << bitsStored.clamp(1, 16)) - 1).toDouble();
    return DicomWindowLevel(center: maxDefault * 0.5, width: maxDefault);
  }

  final bd = ByteData.sublistView(bytes);
  final clampedBits = bitsStored.clamp(1, 16);
  final shift = highBit + 1 - clampedBits;
  final mask = (1 << clampedBits) - 1;
  final signBit = 1 << (clampedBits - 1);

  var minVal = double.infinity;
  var maxVal = double.negativeInfinity;

  for (var i = 0; i < sampleCount; i++) {
    int raw;
    if (isSigned) {
      if (clampedBits == 16 && shift <= 0) {
        raw = bd.getInt16(i * 2, endian);
      } else {
        final u = bd.getUint16(i * 2, endian);
        var v = (shift > 0 ? (u >> shift) : u) & mask;
        if ((v & signBit) != 0) v -= (1 << clampedBits);
        raw = v;
      }
    } else {
      final u = bd.getUint16(i * 2, endian);
      raw = clampedBits < 16
          ? ((shift > 0 ? (u >> shift) : u) & mask)
          : u;
    }
    final x = raw * rescaleSlope + rescaleIntercept;
    if (x < minVal) minVal = x;
    if (x > maxVal) maxVal = x;
  }

  if (!minVal.isFinite || !maxVal.isFinite || maxVal <= minVal) {
    final maxDefault = ((1 << clampedBits) - 1) * rescaleSlope + rescaleIntercept;
    final minDefault =
        (isSigned ? -(1 << (clampedBits - 1)) : 0) * rescaleSlope + rescaleIntercept;
    final w = (maxDefault - minDefault).abs();
    return DicomWindowLevel(
      center: minVal.isFinite ? minVal : (minDefault + maxDefault) * 0.5,
      width: w > 0 ? w : 65535.0,
    );
  }

  return DicomWindowLevel(
    center: (minVal + maxVal) * 0.5,
    width: maxVal - minVal,
  );
}

/// Normalizes 16-bit monochrome pixel data to 8-bit grayscale [Uint8List] (`16 -> 8` bit)
/// using DICOM Window Center / Window Width (VOI LUT) and Rescale Slope / Intercept.
Uint8List normalize16BitGrayscaleTo8Bit(
  Uint8List bytes, {
  required int width,
  required int height,
  Endian endian = Endian.little,
  int bitsStored = 16,
  int highBit = 15,
  bool isSigned = false,
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invert = false,
  bool autoWindow = false,
}) {
  final pixelCount = width * height;
  if (pixelCount <= 0) return Uint8List(0);
  final out = Uint8List(pixelCount);
  final availableSamples = math.min(pixelCount, bytes.length ~/ 2);
  if (availableSamples <= 0) return out;

  final clampedBits = bitsStored.clamp(1, 16);
  final shift = highBit + 1 - clampedBits;
  final mask = (1 << clampedBits) - 1;
  final signBit = 1 << (clampedBits - 1);

  double c;
  double w;
  if (windowCenter != null && windowWidth != null && windowWidth > 0) {
    c = windowCenter;
    w = windowWidth;
  } else if (autoWindow) {
    final auto = computeAutoWindowLevel16Bit(
      bytes,
      endian: endian,
      bitsStored: clampedBits,
      highBit: highBit,
      isSigned: isSigned,
      rescaleSlope: rescaleSlope,
      rescaleIntercept: rescaleIntercept,
    );
    c = windowCenter ?? auto.center;
    w = windowWidth ?? auto.width;
  } else {
    final minRaw = isSigned ? -(1 << (clampedBits - 1)) : 0;
    final maxRaw = isSigned ? ((1 << (clampedBits - 1)) - 1) : ((1 << clampedBits) - 1);
    final minVal = minRaw * rescaleSlope + rescaleIntercept;
    final maxVal = maxRaw * rescaleSlope + rescaleIntercept;
    c = windowCenter ?? ((minVal + maxVal) * 0.5);
    w = windowWidth ?? (maxVal - minVal).abs();
    if (w <= 0) w = 65535.0;
  }

  final low = c - w * 0.5;
  final high = c + w * 0.5;
  final invW = w > 1.0 ? (255.0 / w) : 0.0;
  final bd = ByteData.sublistView(bytes);

  for (var i = 0; i < availableSamples; i++) {
    int raw;
    if (isSigned) {
      if (clampedBits == 16 && shift <= 0) {
        raw = bd.getInt16(i * 2, endian);
      } else {
        final u = bd.getUint16(i * 2, endian);
        var v = (shift > 0 ? (u >> shift) : u) & mask;
        if ((v & signBit) != 0) v -= (1 << clampedBits);
        raw = v;
      }
    } else {
      final u = bd.getUint16(i * 2, endian);
      raw = clampedBits < 16
          ? ((shift > 0 ? (u >> shift) : u) & mask)
          : u;
    }

    final x = raw * rescaleSlope + rescaleIntercept;
    int v;
    if (w <= 1.0) {
      v = x <= c - 0.5 ? 0 : 255;
    } else if (x <= low) {
      v = 0;
    } else if (x >= high) {
      v = 255;
    } else {
      v = ((x - low) * invW).round();
      if (v < 0) {
        v = 0;
      } else if (v > 255) {
        v = 255;
      }
    }
    if (invert) {
      v = 255 - v;
    }
    out[i] = v;
  }

  return out;
}

/// Normalizes 8-bit monochrome pixel data using optional Window Center / Window Width.
Uint8List normalize8BitGrayscale(
  Uint8List bytes, {
  required int width,
  required int height,
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invert = false,
}) {
  final pixelCount = width * height;
  if (pixelCount <= 0) return Uint8List(0);
  final count = math.min(pixelCount, bytes.length);
  if (windowCenter == null &&
      windowWidth == null &&
      rescaleSlope == 1.0 &&
      rescaleIntercept == 0.0 &&
      !invert &&
      bytes.length == pixelCount) {
    return bytes;
  }

  final out = Uint8List(pixelCount);
  final hasWindow =
      windowCenter != null || windowWidth != null || rescaleSlope != 1.0 || rescaleIntercept != 0.0;
  final c = windowCenter ?? 127.5;
  final w = (windowWidth != null && windowWidth > 0) ? windowWidth : 255.0;
  final low = c - w * 0.5;
  final high = c + w * 0.5;
  final invW = w > 1.0 ? (255.0 / w) : 0.0;

  for (var i = 0; i < count; i++) {
    int v = bytes[i];
    if (hasWindow) {
      final x = v * rescaleSlope + rescaleIntercept;
      if (w <= 1.0) {
        v = x <= c - 0.5 ? 0 : 255;
      } else if (x <= low) {
        v = 0;
      } else if (x >= high) {
        v = 255;
      } else {
        v = ((x - low) * invW).round().clamp(0, 255);
      }
    }
    if (invert) {
      v = 255 - v;
    }
    out[i] = v;
  }
  return out;
}

/// Converts normalized 8-bit grayscale intensities (`width * height`) into an 8-bit RGB [img.Image]
/// ready for Skia / Flutter texture upload, with optional pseudo-color tinting ([displayColor]).
img.Image grayscale8BitToRgbImage(
  Uint8List intensities, {
  required int width,
  required int height,
  int? displayColor,
}) {
  final pixelCount = width * height;
  final rgb = Uint8List(pixelCount * 3);
  final count = math.min(pixelCount, intensities.length);

  if (displayColor != null && displayColor != 0 && displayColor != 0xFFFFFF) {
    final targetR = (displayColor >> 16) & 0xFF;
    final targetG = (displayColor >> 8) & 0xFF;
    final targetB = displayColor & 0xFF;
    for (var i = 0, p = 0; i < count; i++, p += 3) {
      final v = intensities[i];
      rgb[p] = (v * targetR) ~/ 255;
      rgb[p + 1] = (v * targetG) ~/ 255;
      rgb[p + 2] = (v * targetB) ~/ 255;
    }
  } else {
    for (var i = 0, p = 0; i < count; i++, p += 3) {
      final v = intensities[i];
      rgb[p] = v;
      rgb[p + 1] = v;
      rgb[p + 2] = v;
    }
  }

  return img.Image.fromBytes(
    width: width,
    height: height,
    bytes: rgb.buffer,
    numChannels: 3,
    order: img.ChannelOrder.rgb,
  );
}

/// Normalizes 16-bit monochrome pixel data (`16 -> 8` bit) with Window Center / Window Width
/// and returns an 8-bit [img.Image] suitable for Skia / Flutter textures.
img.Image decode16BitGrayscaleToImage(
  Uint8List bytes, {
  required int width,
  required int height,
  Endian endian = Endian.little,
  int bitsStored = 16,
  int highBit = 15,
  bool isSigned = false,
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invert = false,
  bool autoWindow = false,
  int? displayColor,
}) {
  final normalized = normalize16BitGrayscaleTo8Bit(
    bytes,
    width: width,
    height: height,
    endian: endian,
    bitsStored: bitsStored,
    highBit: highBit,
    isSigned: isSigned,
    windowCenter: windowCenter,
    windowWidth: windowWidth,
    rescaleSlope: rescaleSlope,
    rescaleIntercept: rescaleIntercept,
    invert: invert,
    autoWindow: autoWindow,
  );
  return grayscale8BitToRgbImage(
    normalized,
    width: width,
    height: height,
    displayColor: displayColor,
  );
}

({
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope,
  double rescaleIntercept,
  bool invertMonochrome1,
}) _resolveFrameVoiLut(
  DicomFile dicom,
  int frameIndex, {
  double? windowCenter,
  double? windowWidth,
}) {
  final desc = (dicom.perFrameDescriptors != null &&
          frameIndex >= 0 &&
          frameIndex < dicom.perFrameDescriptors!.length)
      ? dicom.perFrameDescriptors![frameIndex]
      : null;

  var effCenter = windowCenter ??
      desc?.windowCenter ??
      _asDouble(dicom.tags[DicomTag.windowCenter]);
  var effWidth = windowWidth ??
      desc?.windowWidth ??
      _asDouble(dicom.tags[DicomTag.windowWidth]);

  if (effCenter == null || effWidth == null) {
    final minPix = _asDouble(dicom.tags[DicomTag.smallestImagePixelValue]);
    final maxPix = _asDouble(dicom.tags[DicomTag.largestImagePixelValue]);
    if (minPix != null && maxPix != null && maxPix > minPix) {
      effCenter ??= (minPix + maxPix) * 0.5;
      effWidth ??= maxPix - minPix;
    }
  }

  final slope =
      desc?.rescaleSlope ?? _asDouble(dicom.tags[DicomTag.rescaleSlope]) ?? 1.0;
  final intercept = desc?.rescaleIntercept ??
      _asDouble(dicom.tags[DicomTag.rescaleIntercept]) ??
      0.0;
  final photo = dicom.tags[DicomTag.photometricInterpretation]
          ?.toString()
          .trim()
          .toUpperCase() ??
      'MONOCHROME2';

  return (
    windowCenter: effCenter,
    windowWidth: effWidth,
    rescaleSlope: slope,
    rescaleIntercept: intercept,
    invertMonochrome1: photo == 'MONOCHROME1',
  );
}

Future<Uint8List?> extractDicomFrame(DicomFile dicom, int frameIndex, {CancellationToken? cancelToken}) async {
  if (frameIndex < 0) return null;
  final numFrames = _asInt(dicom.tags[DicomTag.numberOfFrames]) ?? 1;
  if (frameIndex >= numFrames) return null;
  if (cancelToken?.isCancelled == true) return null;

  if (dicom.isEncapsulated) {
    return dicom._readFrame(frameIndex, cancelToken: cancelToken);
  }

  final rows = _asInt(dicom.tags[DicomTag.rows]) ?? 0;
  final columns = _asInt(dicom.tags[DicomTag.columns]) ?? 0;
  final samples = _asInt(dicom.tags[DicomTag.samplesPerPixel]) ?? 1;
  final bitsAlloc = _asInt(dicom.tags[DicomTag.bitsAllocated]) ?? 8;
  final bytesPerPixel = (bitsAlloc / 8).ceil() * samples;
  final frameSize = rows * columns * bytesPerPixel;
  if (frameSize <= 0) return null;
  final offset = dicom.firstFragmentOffset + frameIndex * frameSize;
  return dicom.readBytesAt(offset, frameSize, cancelToken: cancelToken);
}

/// Extracts a frame as normalized 8-bit grayscale intensity values (`width * height` bytes).
Future<Uint8List?> extractDicomFrameIntensity8Bit(
  DicomFile dicom,
  int frameIndex, {
  double? windowCenter,
  double? windowWidth,
  bool autoWindow = false,
  CancellationToken? cancelToken,
}) async {
  final bytes = await extractDicomFrame(dicom, frameIndex, cancelToken: cancelToken);
  if (bytes == null || bytes.isEmpty || cancelToken?.isCancelled == true) return null;

  final rows = _asInt(dicom.tags[DicomTag.rows]) ?? 0;
  final columns = _asInt(dicom.tags[DicomTag.columns]) ?? 0;
  final samples = _asInt(dicom.tags[DicomTag.samplesPerPixel]) ?? 1;
  final bitsAlloc = _asInt(dicom.tags[DicomTag.bitsAllocated]) ?? 8;
  final bitsStored = _asInt(dicom.tags[DicomTag.bitsStored]) ?? bitsAlloc;
  final highBit = _asInt(dicom.tags[DicomTag.highBit]) ?? (bitsStored - 1);
  final isSigned = (_asInt(dicom.tags[DicomTag.pixelRepresentation]) ?? 0) != 0;
  final voi = _resolveFrameVoiLut(
    dicom,
    frameIndex,
    windowCenter: windowCenter,
    windowWidth: windowWidth,
  );

  if (!dicom.isEncapsulated) {
    if (bitsAlloc == 16 && samples == 1) {
      return normalize16BitGrayscaleTo8Bit(
        bytes,
        width: columns,
        height: rows,
        endian: dicom.endian,
        bitsStored: bitsStored,
        highBit: highBit,
        isSigned: isSigned,
        windowCenter: voi.windowCenter,
        windowWidth: voi.windowWidth,
        rescaleSlope: voi.rescaleSlope,
        rescaleIntercept: voi.rescaleIntercept,
        invert: voi.invertMonochrome1,
        autoWindow: autoWindow,
      );
    }
    if (bitsAlloc == 8 && samples == 1) {
      return normalize8BitGrayscale(
        bytes,
        width: columns,
        height: rows,
        windowCenter: voi.windowCenter,
        windowWidth: voi.windowWidth,
        rescaleSlope: voi.rescaleSlope,
        rescaleIntercept: voi.rescaleIntercept,
        invert: voi.invertMonochrome1,
      );
    }
  }

  final decoded = await extractDicomFrameAsImage(
    dicom,
    frameIndex,
    windowCenter: windowCenter,
    windowWidth: windowWidth,
    autoWindow: autoWindow,
    cancelToken: cancelToken,
  );
  if (decoded == null) return null;
  final out = Uint8List(decoded.width * decoded.height);
  var idx = 0;
  for (final p in decoded) {
    out[idx++] = p.r.toInt().clamp(0, 255);
  }
  return out;
}

Future<img.Image?> extractDicomFrameAsImage(
  DicomFile dicom,
  int frameIndex, {
  double? windowCenter,
  double? windowWidth,
  bool autoWindow = false,
  int? displayColor,
  CancellationToken? cancelToken,
}) async {
  final bytes = await extractDicomFrame(dicom, frameIndex, cancelToken: cancelToken);
  if (bytes == null || bytes.isEmpty || cancelToken?.isCancelled == true) return null;

  final rows = _asInt(dicom.tags[DicomTag.rows]) ?? 0;
  final columns = _asInt(dicom.tags[DicomTag.columns]) ?? 0;
  final samples = _asInt(dicom.tags[DicomTag.samplesPerPixel]) ?? 1;
  final bitsAlloc = _asInt(dicom.tags[DicomTag.bitsAllocated]) ?? 8;
  final bitsStored = _asInt(dicom.tags[DicomTag.bitsStored]) ?? bitsAlloc;
  final highBit = _asInt(dicom.tags[DicomTag.highBit]) ?? (bitsStored - 1);
  final isSigned = (_asInt(dicom.tags[DicomTag.pixelRepresentation]) ?? 0) != 0;
  final photoInterp =
      dicom.tags[DicomTag.photometricInterpretation]?.toString().trim() ??
          'MONOCHROME2';
  final voi = _resolveFrameVoiLut(
    dicom,
    frameIndex,
    windowCenter: windowCenter,
    windowWidth: windowWidth,
  );

  if (dicom.isEncapsulated) {
    var decoded = await _decodeEncapsulatedAsync(
      bytes,
      dicom.transferSyntax,
      photoInterp,
      windowCenter: voi.windowCenter,
      windowWidth: voi.windowWidth,
      rescaleSlope: voi.rescaleSlope,
      rescaleIntercept: voi.rescaleIntercept,
      invertMonochrome1: voi.invertMonochrome1,
    );
    if (decoded == null &&
        bitsAlloc == 16 &&
        samples == 1 &&
        columns > 0 &&
        rows > 0 &&
        bytes.length >= columns * rows * 2) {
      return decode16BitGrayscaleToImage(
        bytes,
        width: columns,
        height: rows,
        endian: dicom.endian,
        bitsStored: bitsStored,
        highBit: highBit,
        isSigned: isSigned,
        windowCenter: voi.windowCenter,
        windowWidth: voi.windowWidth,
        rescaleSlope: voi.rescaleSlope,
        rescaleIntercept: voi.rescaleIntercept,
        invert: voi.invertMonochrome1,
        autoWindow: autoWindow,
        displayColor: displayColor,
      );
    }
    if (decoded != null && displayColor != null && displayColor != 0 && displayColor != 0xFFFFFF) {
      decoded = _tintImageRgb(decoded, displayColor);
    }
    return decoded;
  }

  if (columns <= 0 || rows <= 0) return null;

  if (bitsAlloc == 16 && samples == 1) {
    return decode16BitGrayscaleToImage(
      bytes,
      width: columns,
      height: rows,
      endian: dicom.endian,
      bitsStored: bitsStored,
      highBit: highBit,
      isSigned: isSigned,
      windowCenter: voi.windowCenter,
      windowWidth: voi.windowWidth,
      rescaleSlope: voi.rescaleSlope,
      rescaleIntercept: voi.rescaleIntercept,
      invert: voi.invertMonochrome1,
      autoWindow: autoWindow,
      displayColor: displayColor,
    );
  }

  if (bitsAlloc == 16 && samples == 3) {
    final pixelCount = columns * rows;
    if (bytes.length < pixelCount * 6) return null;
    final bd = ByteData.sublistView(bytes);
    final rgb = Uint8List(pixelCount * 3);
    final shift = (bitsStored.clamp(8, 16) - 8);
    for (var i = 0; i < pixelCount * 3; i++) {
      rgb[i] = (bd.getUint16(i * 2, dicom.endian) >> shift).clamp(0, 255);
    }
    var image = img.Image.fromBytes(
      width: columns,
      height: rows,
      bytes: rgb.buffer,
      numChannels: 3,
      order: img.ChannelOrder.rgb,
    );
    if (displayColor != null && displayColor != 0 && displayColor != 0xFFFFFF) {
      image = _tintImageRgb(image, displayColor);
    }
    return image;
  }

  if (bitsAlloc == 8 && samples == 3) {
    var image = img.Image.fromBytes(
      width: columns,
      height: rows,
      bytes: bytes.buffer,
      numChannels: 3,
      order: img.ChannelOrder.rgb,
    );
    if ( _isYbrFull422(photoInterp) || photoInterp.toUpperCase() == 'YBR_FULL') {
      image = _convertYbrToRgbImage(image);
    }
    if (displayColor != null && displayColor != 0 && displayColor != 0xFFFFFF) {
      image = _tintImageRgb(image, displayColor);
    }
    return image;
  }

  if (bitsAlloc == 8 && samples == 1) {
    final normalized = normalize8BitGrayscale(
      bytes,
      width: columns,
      height: rows,
      windowCenter: voi.windowCenter,
      windowWidth: voi.windowWidth,
      rescaleSlope: voi.rescaleSlope,
      rescaleIntercept: voi.rescaleIntercept,
      invert: voi.invertMonochrome1,
    );
    if (displayColor != null && displayColor != 0 && displayColor != 0xFFFFFF) {
      return grayscale8BitToRgbImage(
        normalized,
        width: columns,
        height: rows,
        displayColor: displayColor,
      );
    }
    return grayscale8BitToRgbImage(
      normalized,
      width: columns,
      height: rows,
    );
  }
  return null;
}

img.Image _tintImageRgb(img.Image image, int displayColor) {
  final targetR = (displayColor >> 16) & 0xFF;
  final targetG = (displayColor >> 8) & 0xFF;
  final targetB = displayColor & 0xFF;
  if (targetR == 255 && targetG == 255 && targetB == 255) return image;

  if (image.numChannels < 3) {
    final out = img.Image(width: image.width, height: image.height, numChannels: 3);
    for (var y = 0; y < image.height; y++) {
      for (var x = 0; x < image.width; x++) {
        final v = image.getPixel(x, y).r.toInt();
        out.setPixelRgb(
          x,
          y,
          (v * targetR) ~/ 255,
          (v * targetG) ~/ 255,
          (v * targetB) ~/ 255,
        );
      }
    }
    return out;
  }

  for (final p in image) {
    p.r = (p.r * targetR) ~/ 255;
    p.g = (p.g * targetG) ~/ 255;
    p.b = (p.b * targetB) ~/ 255;
  }
  return image;
}

img.Image _convertYbrToRgbImage(img.Image image) {
  for (final p in image) {
    final y = p.r.toDouble();
    final cb = p.g.toDouble() - 128.0;
    final cr = p.b.toDouble() - 128.0;
    p.r = (y + 1.402 * cr).round().clamp(0, 255);
    p.g = (y - 0.344136 * cb - 0.714136 * cr).round().clamp(0, 255);
    p.b = (y + 1.772 * cb).round().clamp(0, 255);
  }
  return image;
}

Future<img.Image?> _decodeEncapsulatedAsync(
  Uint8List bytes,
  String transferSyntax,
  String? photometricInterpretation, {
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invertMonochrome1 = false,
}) async {
  try {
    final worker = await _DecodePool.acquire();
    final reply = ReceivePort();
    try {
      worker.send([
        reply.sendPort,
        bytes,
        transferSyntax,
        photometricInterpretation,
        windowCenter,
        windowWidth,
        rescaleSlope,
        rescaleIntercept,
        invertMonochrome1,
      ]);
      final message = await reply.first;
      if (message == null) return null;
      final parts = message as List;
      return _imageFromRaw(parts[0] as int, parts[1] as int, parts[2] as Uint8List, parts[3] as int);
    } finally {
      reply.close();
      _DecodePool.release(worker);
    }
  } catch (_) {
    return _decodeEncapsulated(
      bytes,
      transferSyntax,
      photometricInterpretation,
      windowCenter: windowCenter,
      windowWidth: windowWidth,
      rescaleSlope: rescaleSlope,
      rescaleIntercept: rescaleIntercept,
      invertMonochrome1: invertMonochrome1,
    );
  }
}

img.Image? _imageFromRaw(int width, int height, Uint8List bytes, int channels) {
  if (width <= 0 || height <= 0 || bytes.isEmpty) return null;
  final order = channels >= 4
      ? img.ChannelOrder.rgba
      : channels == 3
          ? img.ChannelOrder.rgb
          : img.ChannelOrder.red;
  return img.Image.fromBytes(
    width: width,
    height: height,
    bytes: Uint8List.fromList(bytes).buffer,
    numChannels: channels,
    order: order,
  );
}

img.Image? _normalizeDecodedImageIf16Bit(
  img.Image? decoded, {
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invertMonochrome1 = false,
}) {
  if (decoded == null) return null;
  if (decoded.format != img.Format.uint16 &&
      windowCenter == null &&
      windowWidth == null &&
      !invertMonochrome1) {
    return decoded;
  }

  final is16 = decoded.format == img.Format.uint16;
  final maxRaw = is16 ? 65535.0 : 255.0;
  final defaultMax = maxRaw * rescaleSlope + rescaleIntercept;
  final defaultMin = rescaleIntercept;
  final c = windowCenter ?? ((defaultMin + defaultMax) * 0.5);
  final w = (windowWidth != null && windowWidth > 0)
      ? windowWidth
      : (defaultMax - defaultMin).abs();
  final low = c - w * 0.5;
  final high = c + w * 0.5;
  final invW = w > 1.0 ? (255.0 / w) : 0.0;

  if (decoded.numChannels == 1 || is16) {
    final rgb = Uint8List(decoded.width * decoded.height * 3);
    var p = 0;
    for (final px in decoded) {
      final raw = px.r.toDouble();
      final x = raw * rescaleSlope + rescaleIntercept;
      int v;
      if (w <= 1.0) {
        v = x <= c - 0.5 ? 0 : 255;
      } else if (x <= low) {
        v = 0;
      } else if (x >= high) {
        v = 255;
      } else {
        v = ((x - low) * invW).round().clamp(0, 255);
      }
      if (invertMonochrome1) v = 255 - v;
      rgb[p] = v;
      rgb[p + 1] = v;
      rgb[p + 2] = v;
      p += 3;
    }
    return img.Image.fromBytes(
      width: decoded.width,
      height: decoded.height,
      bytes: rgb.buffer,
      numChannels: 3,
      order: img.ChannelOrder.rgb,
    );
  }
  return decoded;
}

img.Image? _decodeEncapsulated(
  Uint8List bytes,
  String transferSyntax,
  String? photometricInterpretation, {
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invertMonochrome1 = false,
}) {
  try {
    switch (transferSyntax) {
      case '1.2.840.10008.1.2.4.50':
      case '1.2.840.10008.1.2.4.51':
      case '1.2.840.10008.1.2.4.57':
      case '1.2.840.10008.1.2.4.70':
        return _normalizeDecodedImageIf16Bit(
          img.decodeJpg(bytes),
          windowCenter: windowCenter,
          windowWidth: windowWidth,
          rescaleSlope: rescaleSlope,
          rescaleIntercept: rescaleIntercept,
          invertMonochrome1: invertMonochrome1,
        );
      case '1.2.840.10008.1.2.4.90':
      case '1.2.840.10008.1.2.4.91':
      case '1.2.840.10008.1.2.4.201':
      case '1.2.840.10008.1.2.4.202':
      case '1.2.840.10008.1.2.4.203':
        return _decodeDicomJpeg2000(
          bytes,
          photometricInterpretation,
          windowCenter: windowCenter,
          windowWidth: windowWidth,
          rescaleSlope: rescaleSlope,
          rescaleIntercept: rescaleIntercept,
          invertMonochrome1: invertMonochrome1,
        );
      default:
        if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
          return _normalizeDecodedImageIf16Bit(
            img.decodeJpg(bytes),
            windowCenter: windowCenter,
            windowWidth: windowWidth,
            rescaleSlope: rescaleSlope,
            rescaleIntercept: rescaleIntercept,
            invertMonochrome1: invertMonochrome1,
          );
        }
        if (bytes.length >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
          return _normalizeDecodedImageIf16Bit(
            img.decodePng(bytes),
            windowCenter: windowCenter,
            windowWidth: windowWidth,
            rescaleSlope: rescaleSlope,
            rescaleIntercept: rescaleIntercept,
            invertMonochrome1: invertMonochrome1,
          );
        }
        if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0x4F) {
          return _decodeDicomJpeg2000(
            bytes,
            photometricInterpretation,
            windowCenter: windowCenter,
            windowWidth: windowWidth,
            rescaleSlope: rescaleSlope,
            rescaleIntercept: rescaleIntercept,
            invertMonochrome1: invertMonochrome1,
          );
        }
        return null;
    }
  } catch (_) {
    return null;
  }
}

void _decodeWorkerMain(SendPort mainPort) {
  final inbox = ReceivePort();
  mainPort.send(inbox.sendPort);
  inbox.listen((message) {
    final reply = message[0] as SendPort;
    final bytes = message[1] as Uint8List;
    final transferSyntax = message[2] as String;
    final photometricInterpretation = message.length > 3 ? message[3] as String? : null;
    final windowCenter = message.length > 4 ? message[4] as double? : null;
    final windowWidth = message.length > 5 ? message[5] as double? : null;
    final rescaleSlope = message.length > 6 ? (message[6] as double? ?? 1.0) : 1.0;
    final rescaleIntercept = message.length > 7 ? (message[7] as double? ?? 0.0) : 0.0;
    final invertMonochrome1 = message.length > 8 ? (message[8] as bool? ?? false) : false;
    try {
      final image = _decodeEncapsulated(
        bytes,
        transferSyntax,
        photometricInterpretation,
        windowCenter: windowCenter,
        windowWidth: windowWidth,
        rescaleSlope: rescaleSlope,
        rescaleIntercept: rescaleIntercept,
        invertMonochrome1: invertMonochrome1,
      );
      if (image == null) {
        reply.send(null);
        return;
      }
      reply.send([
        image.width,
        image.height,
        Uint8List.fromList(image.getBytes()),
        image.numChannels,
      ]);
    } catch (_) {
      reply.send(null);
    }
  });
}

class _DecodePool {
  static const int _size = 2;
  static final List<SendPort> _idle = [];
  static final List<Completer<SendPort>> _waiters = [];
  static int _started = 0;

  static Future<SendPort> acquire() async {
    if (_idle.isNotEmpty) return _idle.removeLast();
    if (_started < _size) {
      _started++;
      try {
        return await _spawn();
      } catch (_) {
        _started--;
        rethrow;
      }
    }
    final waiter = Completer<SendPort>();
    _waiters.add(waiter);
    return waiter.future;
  }

  static void release(SendPort port) {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) {
        waiter.complete(port);
        return;
      }
    }
    _idle.add(port);
  }

  static Future<SendPort> _spawn() async {
    final ready = ReceivePort();
    await Isolate.spawn(_decodeWorkerMain, ready.sendPort);
    final port = await ready.first as SendPort;
    ready.close();
    return port;
  }
}

bool _isYbrFull422(String? photometricInterpretation) {
  return photometricInterpretation?.trim().toUpperCase() == 'YBR_FULL_422';
}

/// JPEG 2000 codestream (`FF 4F`) used by DICOM transfer syntax 1.2.840.10008.1.2.4.90/91.
img.Image? _decodeDicomJpeg2000(
  Uint8List bytes,
  String? photometricInterpretation, {
  double? windowCenter,
  double? windowWidth,
  double rescaleSlope = 1.0,
  double rescaleIntercept = 0.0,
  bool invertMonochrome1 = false,
}) {
  try {
    final jpx = JpxImage();
    jpx.parse(
      bytes,
      convertYbrFull422: _isYbrFull422(photometricInterpretation),
      windowCenter: windowCenter,
      windowWidth: windowWidth,
      rescaleSlope: rescaleSlope,
      rescaleIntercept: rescaleIntercept,
      invertMonochrome1: invertMonochrome1,
    );
    if (jpx.width <= 0 || jpx.height <= 0 || jpx.tiles.isEmpty) {
      return null;
    }

    if (jpx.tiles.length == 1 &&
        jpx.tiles[0].left == 0 &&
        jpx.tiles[0].top == 0 &&
        jpx.tiles[0].width == jpx.width &&
        jpx.tiles[0].height == jpx.height) {
      return img.Image.fromBytes(
        width: jpx.width,
        height: jpx.height,
        bytes: jpx.tiles[0].items.buffer,
        numChannels: 4,
        order: img.ChannelOrder.rgba,
      );
    }

    final image = img.Image(width: jpx.width, height: jpx.height, numChannels: 4);
    for (final tile in jpx.tiles) {
      if (tile.width <= 0 || tile.height <= 0) continue;
      final tileImg = img.Image.fromBytes(
        width: tile.width,
        height: tile.height,
        bytes: tile.items.buffer,
        numChannels: 4,
        order: img.ChannelOrder.rgba,
      );
      img.compositeImage(image, tileImg, dstX: tile.left, dstY: tile.top);
    }
    return image;
  } catch (_) {
    return null;
  }
}
