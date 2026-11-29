import 'dart:typed_data';

import 'dicom.dart';
import 'dicom_annotation_models.dart';

/// Classifies the DICOM instance type based on its SOP Class UID and characteristic tags.
DicomInstanceKind classifyDicomInstance(dynamic source) {
  if (source is! DicomFile) {
    throw ArgumentError('Expected DicomFile, got ${source.runtimeType}. '
        'For file paths, use getDicomInstanceKind(path).');
  }
  return _classifyInstance(source);
}

/// Public method for determining the DICOM instance type (accepts a [DicomFile] or [String] filePath).
DicomInstanceKind getDicomInstanceKind(dynamic source) {
  if (source is DicomFile) {
    return _classifyInstance(source);
  }
  if (source is String) {
    // Synchronously checking tags is not possible because opening is async.
    // For synchronous dispatch, caller should pass DicomFile.
    throw ArgumentError(
        'getDicomInstanceKind requires an open DicomFile. For asynchronous file paths, use getDicomInstanceKindFromFile.');
  }
  throw ArgumentError('Expected DicomFile, got ${source.runtimeType}');
}

/// Asynchronously determines the DICOM instance type from a file path.
Future<DicomInstanceKind> getDicomInstanceKindFromFile(String filePath) async {
  final dicom = await openDicomFile(filePath, maxConcurrency: 1);
  if (dicom == null) return DicomInstanceKind.other;
  try {
    return _classifyInstance(dicom);
  } finally {
    await dicom.close();
  }
}

DicomInstanceKind _classifyInstance(DicomFile dicom) {
  final sopClass =
      dicom.tags[DicomTag.sopClassUid]?.toString().trim().toLowerCase() ?? '';

  // 1. Encapsulated Document: 1.2.840.10008.5.1.4.1.1.104.* or tag (0x0042, 0x0011)
  if (sopClass == '1.2.840.10008.5.1.4.1.1.104.1' ||
      sopClass == '1.2.840.10008.5.1.4.1.1.104.2' ||
      sopClass == '1.2.840.10008.5.1.4.1.1.104.3' ||
      sopClass.startsWith('1.2.840.10008.5.1.4.1.1.104.') ||
      dicom.tags.containsKey(DicomTag.encapsulatedDocument)) {
    return DicomInstanceKind.encapsulatedDocument;
  }

  // 2. Microscopy Bulk Simple Annotations: 1.2.840.10008.5.1.4.1.1.91.1
  // or presence of Annotation Group Sequence (0x0069, 0x0005) or (0x006A, 0x0002)
  if (sopClass == '1.2.840.10008.5.1.4.1.1.91.1' ||
      dicom.tags.containsKey(DicomTag.annotationGroupSequence69) ||
      dicom.tags.containsKey(DicomTag.annotationGroupSequence6A)) {
    return DicomInstanceKind.microscopyAnnotation;
  }

  // 3. Segmentation: 1.2.840.10008.5.1.4.1.1.66.4 (Segmentation Storage), 66.5 (Surface Segmentation)
  // or presence of Segment Sequence (0x0062, 0x0002)
  if (sopClass == '1.2.840.10008.5.1.4.1.1.66.4' ||
      sopClass == '1.2.840.10008.5.1.4.1.1.66.5' ||
      dicom.tags.containsKey(DicomTag.segmentSequence) ||
      dicom.tags.containsKey(DicomTag.segmentationType)) {
    return DicomInstanceKind.segmentation;
  }

  // 4. Structured Report: prefix 1.2.840.10008.5.1.4.1.1.88.
  if (sopClass.startsWith('1.2.840.10008.5.1.4.1.1.88.') ||
      dicom.tags.containsKey(DicomTag.contentSequence)) {
    return DicomInstanceKind.structuredReport;
  }

  // 5. Whole Slide Microscopy Image Storage: 1.2.840.10008.5.1.4.1.1.77.1.6 or 77.1.3
  if (sopClass == '1.2.840.10008.5.1.4.1.1.77.1.6' ||
      sopClass == '1.2.840.10008.5.1.4.1.1.77.1.3' ||
      sopClass == '1.2.840.10008.5.1.4.1.1.77.1.4') {
    return DicomInstanceKind.wsiImage;
  }

  return DicomInstanceKind.other;
}

/// Extracts an encapsulated document (PDF, XML, JSON, etc.).
/// Accepts a [DicomFile] or [String] filePath.
Future<DicomEncapsulatedDoc?> readDicomEncapsulatedDocument(
    dynamic source) async {
  if (source is String) {
    return readDicomEncapsulatedDocumentFromFile(source);
  }
  if (source is DicomFile) {
    return _extractEncapsulatedDocument(source);
  }
  throw ArgumentError(
      'Expected DicomFile or String filePath, got ${source.runtimeType}');
}

/// Extracts an encapsulated document from a file path.
Future<DicomEncapsulatedDoc?> readDicomEncapsulatedDocumentFromFile(
    String filePath) async {
  final dicom = await openDicomFile(filePath, maxConcurrency: 1);
  if (dicom == null) return null;
  try {
    return _extractEncapsulatedDocument(dicom);
  } finally {
    await dicom.close();
  }
}

DicomEncapsulatedDoc? _extractEncapsulatedDocument(DicomFile dicom) {
  final rawData = dicom.tags[DicomTag.encapsulatedDocument];
  if (rawData == null) return null;

  Uint8List data;
  if (rawData is Uint8List) {
    data = rawData;
  } else if (rawData is List<int>) {
    data = Uint8List.fromList(rawData);
  } else {
    return null;
  }

  if (data.isEmpty) return null;

  final sopInstanceUid =
      dicom.tags[DicomTag.sopInstanceUid]?.toString().trim() ?? '';
  final seriesInstanceUid =
      dicom.tags[DicomTag.seriesInstanceUid]?.toString().trim();
  final mimeType =
      dicom.tags[DicomTag.mimeTypeOfEncapsulatedDocument]?.toString().trim() ??
          'application/octet-stream';
  final title =
      dicom.tags[DicomTag.encapsulatedDocumentTitle]?.toString().trim() ??
          dicom.tags[DicomTag.seriesDescription]?.toString().trim();
  final seriesDescription =
      dicom.tags[DicomTag.seriesDescription]?.toString().trim();
  final creationDateTime = _parseDicomDateTime(
        dicom.tags[DicomTag.instanceCreationDate],
        dicom.tags[DicomTag.instanceCreationTime],
      ) ??
      _parseDicomDateTime(dicom.tags[DicomTag.acquisitionDateTime]) ??
      _parseDicomDateTime(
        dicom.tags[DicomTag.contentDate],
        dicom.tags[DicomTag.contentTime],
      );

  return DicomEncapsulatedDoc(
    sopInstanceUid: sopInstanceUid,
    seriesInstanceUid: seriesInstanceUid,
    mimeType: mimeType,
    data: data,
    title: title,
    seriesDescription: seriesDescription,
    creationDateTime: creationDateTime,
  );
}

/// Extracts vector microscopy annotations (Microscopy Bulk Simple Annotations).
/// Accepts a [DicomFile] or [String] filePath.
Future<DicomBulkAnnotations?> readDicomBulkAnnotations(dynamic source) async {
  if (source is String) {
    return readDicomBulkAnnotationsFromFile(source);
  }
  if (source is DicomFile) {
    return _extractMicroscopyAnnotations(source);
  }
  throw ArgumentError(
      'Expected DicomFile or String filePath, got ${source.runtimeType}');
}

/// Extracts vector microscopy annotations from a file path.
Future<DicomBulkAnnotations?> readDicomBulkAnnotationsFromFile(
    String filePath) async {
  final dicom = await openDicomFile(filePath, maxConcurrency: 1);
  if (dicom == null) return null;
  try {
    return _extractMicroscopyAnnotations(dicom);
  } finally {
    await dicom.close();
  }
}

DicomBulkAnnotations? _extractMicroscopyAnnotations(DicomFile dicom) {
  final rawSeq = dicom.tags[DicomTag.annotationGroupSequence69] ??
      dicom.tags[DicomTag.annotationGroupSequence6A];
  if (rawSeq is! List || rawSeq.isEmpty) return null;

  final sopInstanceUid =
      dicom.tags[DicomTag.sopInstanceUid]?.toString().trim() ?? '';
  final seriesInstanceUid =
      dicom.tags[DicomTag.seriesInstanceUid]?.toString().trim();
  final seriesDescription =
      dicom.tags[DicomTag.seriesDescription]?.toString().trim();
  final creationDateTime = _parseDicomDateTime(
        dicom.tags[DicomTag.instanceCreationDate],
        dicom.tags[DicomTag.instanceCreationTime],
      ) ??
      _parseDicomDateTime(dicom.tags[DicomTag.acquisitionDateTime]) ??
      _parseDicomDateTime(
        dicom.tags[DicomTag.contentDate],
        dicom.tags[DicomTag.contentTime],
      );

  final groups = <DicomAnnotationGroup>[];

  for (var i = 0; i < rawSeq.length; i++) {
    final item = rawSeq[i];
    if (item is! Map<int, dynamic>) continue;

    final groupNumber = _asInt(item[DicomTag.annotationGroupNumber69] ??
            item[DicomTag.annotationGroupNumber6A]) ??
        (i + 1);
    final label = item[DicomTag.annotationGroupLabel69]?.toString().trim() ??
        item[DicomTag.annotationGroupLabel6A]?.toString().trim() ??
        item[DicomTag.contentLabel]?.toString().trim() ??
        'Group $groupNumber';
    final description =
        item[DicomTag.annotationGroupDescription69]?.toString().trim() ??
            item[DicomTag.annotationGroupDescription6A]?.toString().trim() ??
            item[DicomTag.contentDescription]?.toString().trim();

    // Graphic Type: check (0x0070,0x0023) or (0x0069,0x0007)
    final graphicType = _parseGraphicType(item[DicomTag.graphicType] ??
        item[DicomTag.annotationGroupNumber69]);

    // Coordinates: Float64 (OD) or Float32 (OF)
    final coordinates = _extractCoordinates(item, dicom.endian);

    // Points per object: (0x0069, 0x000C) or (0x0066, 0x0040)
    final pointsPerObject = _extractPointsPerObject(item, dicom.endian);

    // Color: CIELab or RGB
    final argbColor = _extractColor(item);

    // Concept Name, Category, Property Type, Algorithm Name
    final conceptMeaning =
        _getCodeMeaning(item[DicomTag.conceptNameCodeSequence]);
    final category = _getCodeMeaning(
            item[DicomTag.annotationPropertyCategoryCodeSequence6A] ??
                item[DicomTag.segmentedPropertyCategoryCodeSequence]) ??
        conceptMeaning;
    final propertyType = _getCodeMeaning(
        item[DicomTag.annotationPropertyTypeCodeSequence6A] ??
            item[DicomTag.segmentedPropertyTypeCodeSequence]);
    final algorithmName = item[DicomTag.algorithmName]?.toString().trim() ??
        item[DicomTag.segmentAlgorithmName]?.toString().trim();

    groups.add(
      DicomAnnotationGroup(
        groupNumber: groupNumber,
        label: label,
        description: description,
        graphicType: graphicType,
        coordinates: coordinates,
        pointsPerObject: pointsPerObject,
        argbColor: argbColor,
        algorithmName: algorithmName,
        category: category,
        propertyType: propertyType,
      ),
    );
  }

  return DicomBulkAnnotations(
    sopInstanceUid: sopInstanceUid,
    seriesInstanceUid: seriesInstanceUid,
    seriesDescription: seriesDescription,
    creationDateTime: creationDateTime,
    groups: groups,
  );
}

/// Extracts segmentation metadata (DICOM SEG).
/// Accepts a [DicomFile] or [String] filePath.
Future<DicomSegmentationMeta?> readDicomSegmentationMetadata(
    dynamic source) async {
  if (source is String) {
    return readDicomSegmentationMetadataFromFile(source);
  }
  if (source is DicomFile) {
    return _extractSegmentationMetadata(source);
  }
  throw ArgumentError(
      'Expected DicomFile or String filePath, got ${source.runtimeType}');
}

/// Extracts segmentation metadata from a file path.
Future<DicomSegmentationMeta?> readDicomSegmentationMetadataFromFile(
    String filePath) async {
  final dicom = await openDicomFile(filePath, maxConcurrency: 1);
  if (dicom == null) return null;
  try {
    return _extractSegmentationMetadata(dicom);
  } finally {
    await dicom.close();
  }
}

DicomSegmentationMeta? _extractSegmentationMetadata(DicomFile dicom) {
  final rawSegSeq = dicom.tags[DicomTag.segmentSequence];
  final segType =
      dicom.tags[DicomTag.segmentationType]?.toString().trim().toUpperCase();

  if (rawSegSeq == null && segType == null) {
    final sopClass =
        dicom.tags[DicomTag.sopClassUid]?.toString().trim().toLowerCase() ?? '';
    if (sopClass != '1.2.840.10008.5.1.4.1.1.66.4' &&
        sopClass != '1.2.840.10008.5.1.4.1.1.66.5') {
      return null;
    }
  }

  final sopInstanceUid =
      dicom.tags[DicomTag.sopInstanceUid]?.toString().trim() ?? '';
  final seriesInstanceUid =
      dicom.tags[DicomTag.seriesInstanceUid]?.toString().trim();
  final seriesDescription =
      dicom.tags[DicomTag.seriesDescription]?.toString().trim();
  final rows = _asInt(dicom.tags[DicomTag.rows]) ?? 0;
  final columns = _asInt(dicom.tags[DicomTag.columns]) ?? 0;
  final numberOfFrames = _asInt(dicom.tags[DicomTag.numberOfFrames]) ?? 1;

  final segments = <DicomSegmentDescription>[];
  if (rawSegSeq is List) {
    for (var i = 0; i < rawSegSeq.length; i++) {
      final item = rawSegSeq[i];
      if (item is! Map<int, dynamic>) continue;

      final segNum = _asInt(item[DicomTag.segmentNumber]) ?? (i + 1);
      final label = item[DicomTag.segmentLabel]?.toString().trim() ??
          'Segment $segNum';
      final description = item[DicomTag.segmentDescription]?.toString().trim();
      final category = _getCodeMeaning(
          item[DicomTag.segmentedPropertyCategoryCodeSequence]);
      final typeCodeMeaning =
          _getCodeMeaning(item[DicomTag.segmentedPropertyTypeCodeSequence]);
      final algoName = item[DicomTag.algorithmName]?.toString().trim() ??
          item[DicomTag.segmentAlgorithmName]?.toString().trim();
      final algoType = item[DicomTag.segmentAlgorithmType]?.toString().trim();
      final argbColor = _extractColor(item);

      segments.add(
        DicomSegmentDescription(
          segmentNumber: segNum,
          label: label,
          description: description,
          category: category,
          typeCodeMeaning: typeCodeMeaning,
          algoName: algoName,
          algoType: algoType,
          argbColor: argbColor,
        ),
      );
    }
  }

  // Frame to segment mapping
  final frameToSegment = <int, int>{};
  if (dicom.perFrameDescriptors != null &&
      dicom.perFrameDescriptors!.isNotEmpty) {
    for (var i = 0; i < dicom.perFrameDescriptors!.length; i++) {
      final desc = dicom.perFrameDescriptors![i];
      if (desc.segmentNumber != null) {
        frameToSegment[i] = desc.segmentNumber!;
      } else if (segments.length == 1) {
        frameToSegment[i] = segments.first.segmentNumber;
      }
    }
  }

  // Fallback if frameToSegment is empty but segments exist
  if (frameToSegment.isEmpty && segments.isNotEmpty) {
    for (var i = 0; i < numberOfFrames; i++) {
      final segIdx = i < segments.length ? i : 0;
      frameToSegment[i] = segments[segIdx].segmentNumber;
    }
  }

  return DicomSegmentationMeta(
    sopInstanceUid: sopInstanceUid,
    seriesInstanceUid: seriesInstanceUid,
    seriesDescription: seriesDescription,
    segmentationType: segType ?? 'BINARY',
    rows: rows,
    columns: columns,
    numberOfFrames: numberOfFrames,
    segments: segments,
    frameToSegment: frameToSegment,
  );
}

/// Extracts a structured report (DICOM Structured Report / SR).
/// Accepts a [DicomFile] or [String] filePath.
Future<DicomStructuredReport?> readDicomStructuredReport(dynamic source) async {
  if (source is String) {
    return readDicomStructuredReportFromFile(source);
  }
  if (source is DicomFile) {
    return _extractStructuredReport(source);
  }
  throw ArgumentError(
      'Expected DicomFile or String filePath, got ${source.runtimeType}');
}

/// Extracts a structured report from a file path.
Future<DicomStructuredReport?> readDicomStructuredReportFromFile(
    String filePath) async {
  final dicom = await openDicomFile(filePath, maxConcurrency: 1);
  if (dicom == null) return null;
  try {
    return _extractStructuredReport(dicom);
  } finally {
    await dicom.close();
  }
}

DicomStructuredReport? _extractStructuredReport(DicomFile dicom) {
  final sopClass =
      dicom.tags[DicomTag.sopClassUid]?.toString().trim().toLowerCase() ?? '';
  final hasContentSeq = dicom.tags.containsKey(DicomTag.contentSequence);

  if (!sopClass.startsWith('1.2.840.10008.5.1.4.1.1.88.') && !hasContentSeq) {
    return null;
  }

  final sopInstanceUid =
      dicom.tags[DicomTag.sopInstanceUid]?.toString().trim() ?? '';
  final seriesInstanceUid =
      dicom.tags[DicomTag.seriesInstanceUid]?.toString().trim();
  final title = _getCodeMeaning(dicom.tags[DicomTag.conceptNameCodeSequence]) ??
      dicom.tags[DicomTag.seriesDescription]?.toString().trim() ??
      dicom.tags[DicomTag.encapsulatedDocumentTitle]?.toString().trim();
  final completionFlag =
      dicom.tags[DicomTag.completionFlag]?.toString().trim();
  final verificationDateTime = _parseDicomDateTime(
        dicom.tags[DicomTag.verificationDateTime],
      ) ??
      _parseDicomDateTime(
        dicom.tags[DicomTag.instanceCreationDate],
        dicom.tags[DicomTag.instanceCreationTime],
      ) ??
      _parseDicomDateTime(dicom.tags[DicomTag.observationDateTime]);

  final rawContentSeq = dicom.tags[DicomTag.contentSequence];
  final children = <DicomSrNode>[];
  if (rawContentSeq is List) {
    for (final it in rawContentSeq) {
      if (it is Map<int, dynamic>) {
        children.add(_parseSrNode(it, dicom.endian));
      }
    }
  }

  final rootValueType =
      dicom.tags[DicomTag.valueType]?.toString().trim() ?? 'CONTAINER';
  final rootRelType =
      dicom.tags[DicomTag.relationshipType]?.toString().trim() ?? '';

  final rootNode = DicomSrNode(
    relationshipType: rootRelType,
    valueType: rootValueType,
    conceptName: title,
    children: children,
  );

  return DicomStructuredReport(
    sopInstanceUid: sopInstanceUid,
    seriesInstanceUid: seriesInstanceUid,
    title: title,
    verificationDateTime: verificationDateTime,
    completionFlag: completionFlag,
    rootNode: rootNode,
  );
}

DicomSrNode _parseSrNode(Map<int, dynamic> item, Endian endian) {
  final relType =
      item[DicomTag.relationshipType]?.toString().trim() ?? '';
  final valType =
      item[DicomTag.valueType]?.toString().trim().toUpperCase() ?? 'TEXT';
  final conceptName =
      _getCodeMeaning(item[DicomTag.conceptNameCodeSequence]);

  String? textValue;
  if (valType == 'TEXT') {
    textValue = item[DicomTag.textValue]?.toString().trim();
  } else if (valType == 'NUM') {
    textValue = item[DicomTag.numericValue]?.toString().trim() ??
        item[DicomTag.numericValueSequence]?.toString().trim();
  }

  String? codeMeaning;
  if (valType == 'CODE') {
    codeMeaning = _getCodeMeaning(item[DicomTag.conceptCodeSequence]) ??
        item[DicomTag.codeMeaning]?.toString().trim();
  }

  DicomGraphicType? graphicType;
  Float64List? graphicData;
  if (valType == 'SCOORD' || valType == 'SCOORD3D') {
    graphicType = _parseGraphicType(item[DicomTag.graphicType]);
    final rawGData = item[DicomTag.graphicData];
    if (rawGData != null) {
      graphicData = _toFloat64List(rawGData, endian);
    }
  }

  final children = <DicomSrNode>[];
  final childSeq = item[DicomTag.contentSequence];
  if (childSeq is List) {
    for (final child in childSeq) {
      if (child is Map<int, dynamic>) {
        children.add(_parseSrNode(child, endian));
      }
    }
  }

  return DicomSrNode(
    relationshipType: relType,
    valueType: valType,
    conceptName: conceptName,
    textValue: textValue,
    codeMeaning: codeMeaning,
    graphicType: graphicType,
    graphicData: graphicData,
    children: children,
  );
}

// =============================================================================
// HELPER FUNCTIONS
// =============================================================================

int? _asInt(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is List && value.isNotEmpty) return _asInt(value.first);
  return int.tryParse(value.toString().trim());
}

String? _getCodeMeaning(dynamic seq) {
  if (seq == null) return null;
  if (seq is String) return seq.trim();
  if (seq is List && seq.isNotEmpty) {
    final first = seq.first;
    if (first is Map<int, dynamic>) {
      return first[DicomTag.codeMeaning]?.toString().trim() ??
          first[DicomTag.codeValue]?.toString().trim();
    }
    if (first is String) return first.trim();
  }
  return null;
}

DicomGraphicType _parseGraphicType(dynamic raw) {
  if (raw == null) return DicomGraphicType.polygon;
  final str = raw.toString().trim().toUpperCase();
  switch (str) {
    case 'POINT':
    case 'MULTIPOINT':
      return DicomGraphicType.point;
    case 'POLYLINE':
    case 'INTERPOLATED':
    case 'OPEN_POLYLINE':
      return DicomGraphicType.polyline;
    case 'POLYGON':
    case 'CLOSED_POLYLINE':
      return DicomGraphicType.polygon;
    case 'RECTANGLE':
    case 'BOX':
      return DicomGraphicType.rectangle;
    case 'ELLIPSE':
    case 'CIRCLE':
      return DicomGraphicType.ellipse;
    default:
      if (str.contains('POLY') && str.contains('LINE')) {
        return DicomGraphicType.polyline;
      }
      if (str.contains('POLYGON')) return DicomGraphicType.polygon;
      if (str.contains('POINT')) return DicomGraphicType.point;
      if (str.contains('RECT')) return DicomGraphicType.rectangle;
      if (str.contains('ELLIPSE') || str.contains('CIRC')) {
        return DicomGraphicType.ellipse;
      }
      return DicomGraphicType.polygon;
  }
}

Float64List _extractCoordinates(Map<int, dynamic> item, Endian endian) {
  final doubleData = item[DicomTag.doublePointCoordinatesData69] ??
      item[DicomTag.doublePointCoordinatesData66];
  if (doubleData != null) {
    return _toFloat64ListFromDoubleData(doubleData, endian);
  }

  final floatData = item[DicomTag.pointCoordinatesData69] ??
      item[DicomTag.pointCoordinatesData66];
  if (floatData != null) {
    return _toFloat64ListFromFloat32Data(floatData, endian);
  }

  final graphicData = item[DicomTag.graphicData];
  if (graphicData != null) {
    return _toFloat64List(graphicData, endian);
  }

  return Float64List(0);
}

Float64List _toFloat64ListFromDoubleData(dynamic data, Endian endian) {
  if (data is Float64List) return data;
  if (data is Uint8List) {
    final bd = ByteData.sublistView(data);
    final count = data.length ~/ 8;
    final list = Float64List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getFloat64(i * 8, endian);
    }
    return list;
  }
  if (data is List<num>) {
    return Float64List.fromList(data.map((e) => e.toDouble()).toList());
  }
  return Float64List(0);
}

Float64List _toFloat64ListFromFloat32Data(dynamic data, Endian endian) {
  if (data is Float64List) return data;
  if (data is Float32List) {
    final list = Float64List(data.length);
    for (var i = 0; i < data.length; i++) {
      list[i] = data[i];
    }
    return list;
  }
  if (data is Uint8List) {
    final bd = ByteData.sublistView(data);
    final count = data.length ~/ 4;
    final list = Float64List(count);
    for (var i = 0; i < count; i++) {
      list[i] = bd.getFloat32(i * 4, endian);
    }
    return list;
  }
  if (data is List<num>) {
    return Float64List.fromList(data.map((e) => e.toDouble()).toList());
  }
  return Float64List(0);
}

Float64List _toFloat64List(dynamic data, Endian endian) {
  if (data is Float64List) return data;
  if (data is Float32List) return _toFloat64ListFromFloat32Data(data, endian);
  if (data is Uint8List) {
    if (data.length % 8 == 0 && data.length >= 8) {
      return _toFloat64ListFromDoubleData(data, endian);
    }
    return _toFloat64ListFromFloat32Data(data, endian);
  }
  if (data is List<num>) {
    return Float64List.fromList(data.map((e) => e.toDouble()).toList());
  }
  return Float64List(0);
}

Uint32List? _extractPointsPerObject(Map<int, dynamic> item, Endian endian) {
  final raw = item[DicomTag.pointsPerObject69] ??
      item[DicomTag.longPrimitivePointIndexList];
  if (raw == null) return null;
  if (raw is Uint32List) return raw;
  if (raw is Uint8List) {
    final bd = ByteData.sublistView(raw);
    final count = raw.length ~/ 4;
    final out = Uint32List(count);
    for (var i = 0; i < count; i++) {
      out[i] = bd.getUint32(i * 4, endian);
    }
    return out;
  }
  if (raw is List<int>) {
    return Uint32List.fromList(raw);
  }
  if (raw is int) {
    return Uint32List.fromList([raw]);
  }
  return null;
}

int? _extractColor(Map<int, dynamic> item) {
  // Check CIELab: (0x0069,0x0006), (0x006A,0x0006), (0x0062,0x000D), (0x0048,0x0115)
  final cielab = item[DicomTag.recommendedDisplayCielabValue69] ??
      item[DicomTag.recommendedDisplayCielabValue6A] ??
      item[DicomTag.segmentRecommendedDisplayCielabValue] ??
      item[DicomTag.recommendedDisplayCielabValue];
  if (cielab is List<int> && cielab.length >= 3) {
    return cielabToArgb(cielab[0], cielab[1], cielab[2]);
  }

  // Check RGB: (0x0062, 0x000E) or (0x0069, 0x0008)
  final rgb = item[DicomTag.recommendedDisplayRgbValue] ??
      item[DicomTag.recommendedDisplayRgbValue69];
  if (rgb is List<int> && rgb.length >= 3) {
    final r = rgb[0] > 255 ? (rgb[0] >> 8) & 0xFF : rgb[0] & 0xFF;
    final g = rgb[1] > 255 ? (rgb[1] >> 8) & 0xFF : rgb[1] & 0xFF;
    final b = rgb[2] > 255 ? (rgb[2] >> 8) & 0xFF : rgb[2] & 0xFF;
    return 0xFF000000 | (r << 16) | (g << 8) | b;
  }

  if (rgb is int) {
    if ((rgb & 0xFF000000) == 0) {
      return 0xFF000000 | rgb;
    }
    return rgb;
  }

  return null;
}

/// Parses DICOM date and time values (DA, TM, DT, or ISO-8601).
DateTime? _parseDicomDateTime(dynamic dateVal, [dynamic timeVal]) {
  if (dateVal == null && timeVal == null) return null;
  if (dateVal is DateTime) return dateVal;
  final dStr = dateVal is List<int>
      ? String.fromCharCodes(dateVal).replaceAll(' ', '').trim()
      : dateVal?.toString().trim() ?? '';
  final tStr = timeVal is List<int>
      ? String.fromCharCodes(timeVal).replaceAll(' ', '').trim()
      : timeVal?.toString().trim() ?? '';

  if (dStr.isEmpty && tStr.isEmpty) return null;

  // Check for ISO-8601 string
  if (dStr.contains('-') || dStr.contains('T')) {
    final parsed = DateTime.tryParse(dStr);
    if (parsed != null) return parsed;
  }

  final cleanedDate = dStr.replaceAll(RegExp(r'[^0-9]'), '');
  final cleanedTime = tStr.replaceAll(RegExp(r'[^0-9]'), '');

  if (cleanedDate.length < 4 && cleanedTime.isEmpty) return null;

  var year = 1970;
  var month = 1;
  var day = 1;
  var hour = 0;
  var minute = 0;
  var second = 0;
  var millisecond = 0;

  if (cleanedDate.length >= 4) {
    year = int.tryParse(cleanedDate.substring(0, 4)) ?? 1970;
  }
  if (cleanedDate.length >= 6) {
    month = int.tryParse(cleanedDate.substring(4, 6)) ?? 1;
  }
  if (cleanedDate.length >= 8) {
    day = int.tryParse(cleanedDate.substring(6, 8)) ?? 1;
  }

  // If date string contains DT (YYYYMMDDHHMMSS...)
  if (cleanedDate.length >= 10) {
    hour = int.tryParse(cleanedDate.substring(8, 10)) ?? 0;
    if (cleanedDate.length >= 12) {
      minute = int.tryParse(cleanedDate.substring(10, 12)) ?? 0;
    }
    if (cleanedDate.length >= 14) {
      second = int.tryParse(cleanedDate.substring(12, 14)) ?? 0;
    }
    if (cleanedDate.length > 14) {
      final frac = cleanedDate.substring(14);
      final ms = frac.length >= 3 ? frac.substring(0, 3) : frac.padRight(3, '0');
      millisecond = int.tryParse(ms) ?? 0;
    }
  } else if (cleanedTime.isNotEmpty) {
    if (cleanedTime.length >= 2) {
      hour = int.tryParse(cleanedTime.substring(0, 2)) ?? 0;
    }
    if (cleanedTime.length >= 4) {
      minute = int.tryParse(cleanedTime.substring(2, 4)) ?? 0;
    }
    if (cleanedTime.length >= 6) {
      second = int.tryParse(cleanedTime.substring(4, 6)) ?? 0;
    }
    if (cleanedTime.length > 6) {
      final frac = cleanedTime.substring(6);
      final ms = frac.length >= 3 ? frac.substring(0, 3) : frac.padRight(3, '0');
      millisecond = int.tryParse(ms) ?? 0;
    }
  }

  return DateTime.utc(year, month, day, hour, minute, second, millisecond);
}
