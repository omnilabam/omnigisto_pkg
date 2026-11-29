import 'dart:convert';
import 'dart:typed_data';

/// Type of DICOM instance based on its SOP Class UID.
enum DicomInstanceKind {
  wsiImage,
  segmentation,
  microscopyAnnotation,
  structuredReport,
  encapsulatedDocument,
  other,
}

/// 1. Encapsulated document (XML, GeoJSON, PDF, etc.).
class DicomEncapsulatedDoc {
  final String sopInstanceUid;
  final String? seriesInstanceUid;
  final String mimeType; // e.g. "application/pdf", "text/xml", "application/json"
  final Uint8List data; // raw document bytes
  final String? title;
  final String? seriesDescription;
  final DateTime? creationDateTime;

  const DicomEncapsulatedDoc({
    required this.sopInstanceUid,
    this.seriesInstanceUid,
    required this.mimeType,
    required this.data,
    this.title,
    this.seriesDescription,
    this.creationDateTime,
  });

  /// Convenience getter for string content (XML/JSON/GeoJSON).
  String get utf8Content => utf8.decode(data, allowMalformed: true);
}

/// 2. Annotation geometry for DICOM Microscopy Bulk Simple Annotations.
enum DicomGraphicType {
  point,
  polyline,
  polygon,
  rectangle,
  ellipse,
}

/// Group of vector annotations (Annotation Group Sequence: 0x0069,0x0005).
class DicomAnnotationGroup {
  final int groupNumber;
  final String label;
  final String? description;
  final DicomGraphicType graphicType;

  /// X, Y coordinates (in pixels of the base WSI layer).
  /// Even indices (2*i) = X, odd indices (2*i + 1) = Y.
  /// Float64List provides maximum performance for large point counts.
  final Float64List coordinates;

  /// For polygons/polylines: number of points in each object of the group (when the group contains multiple contours).
  final Uint32List? pointsPerObject;

  /// Display color (sRGB 0xAARRGGBB), converted from CIELab or RGB tags.
  final int? argbColor;

  /// Algorithm or classifier identifier (if available).
  final String? algorithmName;
  final String? category;
  final String? propertyType;

  const DicomAnnotationGroup({
    required this.groupNumber,
    required this.label,
    this.description,
    required this.graphicType,
    required this.coordinates,
    this.pointsPerObject,
    this.argbColor,
    this.algorithmName,
    this.category,
    this.propertyType,
  });
}

/// Complete set of vector annotations from a single DICOM file.
class DicomBulkAnnotations {
  final String sopInstanceUid;
  final String? seriesInstanceUid;
  final String? seriesDescription;
  final DateTime? creationDateTime;
  final List<DicomAnnotationGroup> groups;

  const DicomBulkAnnotations({
    required this.sopInstanceUid,
    this.seriesInstanceUid,
    this.seriesDescription,
    this.creationDateTime,
    required this.groups,
  });
}

/// 3. Description of a single segment in DICOM Segmentation (Segment Sequence: 0x0062,0x0002).
class DicomSegmentDescription {
  final int segmentNumber;
  final String label;
  final String? description;
  final String? category;
  final String? typeCodeMeaning;
  final String? algoName;
  final String? algoType; // AUTOMATIC, SEMIAUTOMATIC, MANUAL
  final int? argbColor;

  const DicomSegmentDescription({
    required this.segmentNumber,
    required this.label,
    this.description,
    this.category,
    this.typeCodeMeaning,
    this.algoName,
    this.algoType,
    this.argbColor,
  });
}

/// Metadata of a DICOM Segmentation object.
class DicomSegmentationMeta {
  final String sopInstanceUid;
  final String? seriesInstanceUid;
  final String? seriesDescription;
  final String segmentationType; // BINARY or FRACTIONAL
  final int rows;
  final int columns;
  final int numberOfFrames;
  final List<DicomSegmentDescription> segments;

  /// Map: frame index -> segment number (segmentNumber).
  final Map<int, int> frameToSegment;

  const DicomSegmentationMeta({
    required this.sopInstanceUid,
    this.seriesInstanceUid,
    this.seriesDescription,
    required this.segmentationType,
    required this.rows,
    required this.columns,
    required this.numberOfFrames,
    required this.segments,
    required this.frameToSegment,
  });
}

/// 4. Structured Report content item (Content Sequence: 0x0040,0xA730).
class DicomSrNode {
  final String relationshipType; // CONTAINS, HAS CONCEPT MOD, HAS OBS CONTEXT, etc.
  final String valueType; // TEXT, CODE, NUM, SCOORD, CONTAINER, etc.
  final String? conceptName; // Value from Concept Name Code Sequence (0x0040,0xA043)
  final String? textValue; // Tag (0x0040,0xA160)
  final String? codeMeaning; // Code meaning
  final DicomGraphicType? graphicType; // For SCOORD (0x0070,0x0023)
  final Float64List? graphicData; // SCOORD coordinates (0x0070,0x0022)
  final List<DicomSrNode> children;

  const DicomSrNode({
    required this.relationshipType,
    required this.valueType,
    this.conceptName,
    this.textValue,
    this.codeMeaning,
    this.graphicType,
    this.graphicData,
    this.children = const [],
  });
}

/// Complete Structured Report.
class DicomStructuredReport {
  final String sopInstanceUid;
  final String? seriesInstanceUid;
  final String? title;
  final DateTime? verificationDateTime;
  final String? completionFlag;
  final DicomSrNode rootNode;

  const DicomStructuredReport({
    required this.sopInstanceUid,
    this.seriesInstanceUid,
    this.title,
    this.verificationDateTime,
    this.completionFlag,
    required this.rootNode,
  });
}
