import 'dart:convert';
import 'dart:math' as math;

/// Represents an XML element parsed from Leica SCN ImageDescription XML.
class LeicaXmlElement {
  final String name;
  final Map<String, String> attributes;
  final List<LeicaXmlElement> children;
  final String text;

  const LeicaXmlElement({
    required this.name,
    this.attributes = const {},
    this.children = const [],
    this.text = '',
  });

  /// Finds first child element with [tag] (case-insensitive, ignoring namespace prefix).
  LeicaXmlElement? child(String tag) {
    final lower = tag.toLowerCase();
    for (final c in children) {
      if (c.localName.toLowerCase() == lower) return c;
    }
    return null;
  }

  /// Finds all child elements with [tag] (case-insensitive, ignoring namespace prefix).
  List<LeicaXmlElement> allChildren(String tag) {
    final lower = tag.toLowerCase();
    return children.where((c) => c.localName.toLowerCase() == lower).toList();
  }

  /// Finds all descendants with [tag] recursively.
  List<LeicaXmlElement> findDescendants(String tag) {
    final lower = tag.toLowerCase();
    final result = <LeicaXmlElement>[];
    void recurse(LeicaXmlElement el) {
      if (el.localName.toLowerCase() == lower) {
        result.add(el);
      }
      for (final child in el.children) {
        recurse(child);
      }
    }

    for (final child in children) {
      recurse(child);
    }
    return result;
  }

  /// Returns attribute value matching [name] (case-insensitive).
  String? attr(String name) {
    final lower = name.toLowerCase();
    for (final entry in attributes.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  String get localName {
    final idx = name.indexOf(':');
    return idx >= 0 ? name.substring(idx + 1) : name;
  }
}

/// Lightweight, resilient XML parser for Leica SCN metadata.
class LeicaXmlParser {
  static LeicaXmlElement? parse(String xml) {
    if (xml.isEmpty) return null;
    var pos = 0;

    void skipWhitespace() {
      while (pos < xml.length) {
        final c = xml.codeUnitAt(pos);
        if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
          pos++;
        } else {
          break;
        }
      }
    }

    String unescape(String s) {
      if (!s.contains('&')) return s;
      return s
          .replaceAll('&quot;', '"')
          .replaceAll('&apos;', "'")
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&amp;', '&');
    }

    LeicaXmlElement? parseElement() {
      skipWhitespace();
      if (pos >= xml.length) return null;

      // Skip comments, processing instructions, and doctype
      while (pos < xml.length && xml.startsWith('<?', pos)) {
        final end = xml.indexOf('?>', pos);
        if (end == -1) return null;
        pos = end + 2;
        skipWhitespace();
      }
      while (pos < xml.length && xml.startsWith('<!--', pos)) {
        final end = xml.indexOf('-->', pos);
        if (end == -1) return null;
        pos = end + 3;
        skipWhitespace();
      }
      while (pos < xml.length && xml.startsWith('<!', pos)) {
        final end = xml.indexOf('>', pos);
        if (end == -1) return null;
        pos = end + 1;
        skipWhitespace();
      }

      skipWhitespace();
      if (pos >= xml.length || xml.codeUnitAt(pos) != 0x3C /* '<' */) return null;
      if (pos + 1 < xml.length && xml.codeUnitAt(pos + 1) == 0x2F /* '/' */) {
        return null;
      }

      pos++; // skip '<'
      skipWhitespace();

      final nameStart = pos;
      while (pos < xml.length) {
        final c = xml.codeUnitAt(pos);
        if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x2F /* '/' */ || c == 0x3E /* '>' */) {
          break;
        }
        pos++;
      }
      if (nameStart == pos) return null;
      final rawName = xml.substring(nameStart, pos);
      final tagName = rawName.contains(':') ? rawName.split(':').last : rawName;

      final attrs = <String, String>{};
      while (pos < xml.length) {
        skipWhitespace();
        if (pos >= xml.length) break;
        final c = xml.codeUnitAt(pos);
        if (c == 0x2F /* '/' */ || c == 0x3E /* '>' */) break;

        final attrNameStart = pos;
        while (pos < xml.length) {
          final ac = xml.codeUnitAt(pos);
          if (ac == 0x3D /* '=' */ || ac == 0x20 || ac == 0x09 || ac == 0x0A || ac == 0x0D || ac == 0x2F || ac == 0x3E) {
            break;
          }
          pos++;
        }
        final rawAttrName = xml.substring(attrNameStart, pos);
        final attrName = rawAttrName.contains(':') ? rawAttrName.split(':').last : rawAttrName;

        skipWhitespace();
        if (pos < xml.length && xml.codeUnitAt(pos) == 0x3D) {
          pos++; // skip '='
          skipWhitespace();
          if (pos < xml.length) {
            final quote = xml.codeUnitAt(pos);
            if (quote == 0x22 /* '"' */ || quote == 0x27 /* '\'' */) {
              pos++;
              final valStart = pos;
              while (pos < xml.length && xml.codeUnitAt(pos) != quote) {
                pos++;
              }
              final val = xml.substring(valStart, pos);
              if (pos < xml.length) pos++; // skip closing quote
              attrs[attrName] = unescape(val);
            } else {
              final valStart = pos;
              while (pos < xml.length) {
                final vc = xml.codeUnitAt(pos);
                if (vc == 0x20 || vc == 0x09 || vc == 0x0A || vc == 0x0D || vc == 0x3E || vc == 0x2F) break;
                pos++;
              }
              attrs[attrName] = unescape(xml.substring(valStart, pos));
            }
          }
        } else {
          attrs[attrName] = 'true';
        }
      }

      skipWhitespace();
      if (pos < xml.length && xml.codeUnitAt(pos) == 0x2F) {
        pos++;
        skipWhitespace();
        if (pos < xml.length && xml.codeUnitAt(pos) == 0x3E) pos++;
        return LeicaXmlElement(name: tagName, attributes: attrs);
      }

      if (pos < xml.length && xml.codeUnitAt(pos) == 0x3E) pos++;

      final childElements = <LeicaXmlElement>[];
      final textBuf = StringBuffer();

      while (pos < xml.length) {
        if (xml.startsWith('</', pos)) {
          final closeEnd = xml.indexOf('>', pos);
          if (closeEnd != -1) {
            pos = closeEnd + 1;
          } else {
            pos = xml.length;
          }
          break;
        }

        if (xml.startsWith('<!--', pos)) {
          final commentEnd = xml.indexOf('-->', pos);
          if (commentEnd != -1) {
            pos = commentEnd + 3;
            continue;
          }
        }

        if (xml.startsWith('<![CDATA[', pos)) {
          final cdataEnd = xml.indexOf(']]>', pos);
          if (cdataEnd != -1) {
            textBuf.write(xml.substring(pos + 9, cdataEnd));
            pos = cdataEnd + 3;
            continue;
          }
        }

        if (xml.codeUnitAt(pos) == 0x3C /* '<' */) {
          final child = parseElement();
          if (child != null) {
            childElements.add(child);
          } else {
            pos++;
          }
        } else {
          final textStart = pos;
          while (pos < xml.length && xml.codeUnitAt(pos) != 0x3C) {
            pos++;
          }
          textBuf.write(unescape(xml.substring(textStart, pos)));
        }
      }

      return LeicaXmlElement(
        name: tagName,
        attributes: attrs,
        children: childElements,
        text: textBuf.toString().trim(),
      );
    }

    return parseElement();
  }
}

/// Parsed Leica SCN collection descriptor.
class LeicaScnCollection {
  final String name;
  final String uuid;
  final int sizeX; // nanometers
  final int sizeY; // nanometers
  final String? barcode;
  final String? ocr;
  final List<LeicaScnImage> images;
  final List<LeicaScnSupplementalImage> supplementalImages;

  const LeicaScnCollection({
    required this.name,
    required this.uuid,
    required this.sizeX,
    required this.sizeY,
    this.barcode,
    this.ocr,
    required this.images,
    required this.supplementalImages,
  });

  /// Returns true if [description] contains Leica SCN XML.
  static bool isScnXml(String description) {
    final lower = description.toLowerCase();
    return lower.contains('<scn') || lower.contains(':scn');
  }

  /// Parses Leica SCN collection from XML string.
  static LeicaScnCollection? parseXml(String xml) {
    if (!isScnXml(xml)) return null;

    final root = LeicaXmlParser.parse(xml);
    if (root == null) return null;

    final scnEl = (root.localName.toLowerCase() == 'scn')
        ? root
        : root.findDescendants('scn').firstOrNull ?? root;

    final colEl = scnEl.child('collection') ?? scnEl.findDescendants('collection').firstOrNull;
    if (colEl == null) return null;

    final colName = colEl.attr('name') ?? '';
    final colUuid = colEl.attr('uuid') ?? '';
    final sizeX = int.tryParse(colEl.attr('sizeX') ?? colEl.child('sizeX')?.text ?? '0') ?? 0;
    final sizeY = int.tryParse(colEl.attr('sizeY') ?? colEl.child('sizeY')?.text ?? '0') ?? 0;

    String? barcode = colEl.attr('barcode') ?? colEl.child('barcode')?.text;
    if (barcode != null && barcode.isNotEmpty) {
      barcode = _decodeBarcode(barcode);
    }
    final ocr = colEl.attr('ocr') ?? colEl.child('ocr')?.text;

    final images = <LeicaScnImage>[];
    for (final imgEl in colEl.allChildren('image')) {
      final img = LeicaScnImage.fromXml(imgEl);
      if (img != null) images.add(img);
    }

    final supplemental = <LeicaScnSupplementalImage>[];
    for (final suppEl in colEl.allChildren('supplementalImage')) {
      final supp = LeicaScnSupplementalImage.fromXml(suppEl);
      if (supp != null) supplemental.add(supp);
    }

    return LeicaScnCollection(
      name: colName,
      uuid: colUuid,
      sizeX: sizeX,
      sizeY: sizeY,
      barcode: barcode,
      ocr: ocr,
      images: images,
      supplementalImages: supplemental,
    );
  }

  static String _decodeBarcode(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return trimmed;
    try {
      final decoded = base64.decode(trimmed);
      final isPrintable = decoded.isNotEmpty &&
          decoded.every((b) => (b >= 32 && b <= 126) || b == 9 || b == 10 || b == 13);
      if (isPrintable) {
        return utf8.decode(decoded, allowMalformed: true).trim();
      }
    } catch (_) {}
    return trimmed;
  }
}

/// A supplemental image (e.g. macro, label, barcode, thumbnail) referenced in collection.
class LeicaScnSupplementalImage {
  final String type;
  final int ifd;

  const LeicaScnSupplementalImage({
    required this.type,
    required this.ifd,
  });

  static LeicaScnSupplementalImage? fromXml(LeicaXmlElement el) {
    final type = el.attr('type') ?? el.attr('name') ?? 'supplemental';
    final ifdStr = el.attr('ifd');
    if (ifdStr == null) return null;
    final ifd = int.tryParse(ifdStr);
    if (ifd == null) return null;
    return LeicaScnSupplementalImage(type: type, ifd: ifd);
  }
}

/// Channel definition from illuminationSettings or channelSettings in Leica SCN.
class LeicaScnChannelDef {
  final int index;
  final String id;
  final String name;
  final int? color; // 0xRRGGBB
  final double? wavelength; // nanometers
  final String? illuminationSource;

  const LeicaScnChannelDef({
    required this.index,
    required this.id,
    required this.name,
    this.color,
    this.wavelength,
    this.illuminationSource,
  });

  static LeicaScnChannelDef? fromXml(LeicaXmlElement el, int defaultIndex) {
    final idx = int.tryParse(el.attr('index') ?? el.attr('id') ?? '$defaultIndex') ?? defaultIndex;
    final id = el.attr('id') ?? el.attr('index') ?? '$defaultIndex';
    final name = el.attr('name') ?? el.child('name')?.text ?? (id.isNotEmpty ? 'Channel $id' : 'Channel $defaultIndex');
    final colorStr = el.attr('rgb') ?? el.attr('color') ?? el.attr('displayColor') ?? el.child('color')?.text;
    final color = parseColorValue(colorStr);
    final wlStr = el.attr('wavelength') ?? el.attr('excitationWavelength') ?? el.attr('emissionWavelength') ?? el.child('wavelength')?.text;
    final wavelength = double.tryParse(wlStr ?? '');
    final source = el.attr('illuminationSource') ?? el.child('illuminationSource')?.text;

    return LeicaScnChannelDef(
      index: idx,
      id: id,
      name: name,
      color: color,
      wavelength: wavelength,
      illuminationSource: source,
    );
  }
}

/// Dimension element `<dimension>` inside `<pixels>`.
class LeicaScnDimension {
  final int sizeX;
  final int sizeY;
  final int r; // resolution layer (0 = full resolution)
  final int z; // focal plane
  final int c; // channel index
  final int ifd; // IFD index or byte offset

  const LeicaScnDimension({
    required this.sizeX,
    required this.sizeY,
    required this.r,
    this.z = 0,
    this.c = 0,
    required this.ifd,
  });

  static LeicaScnDimension? fromXml(LeicaXmlElement el) {
    final sx = int.tryParse(el.attr('sizeX') ?? '0') ?? 0;
    final sy = int.tryParse(el.attr('sizeY') ?? '0') ?? 0;
    final r = int.tryParse(el.attr('r') ?? '0') ?? 0;
    final z = int.tryParse(el.attr('z') ?? '0') ?? 0;
    final c = int.tryParse(el.attr('c') ?? '0') ?? 0;
    final ifdStr = el.attr('ifd');
    if (ifdStr == null) return null;
    final ifd = int.tryParse(ifdStr);
    if (ifd == null) return null;
    return LeicaScnDimension(
      sizeX: sx,
      sizeY: sy,
      r: r,
      z: z,
      c: c,
      ifd: ifd,
    );
  }
}

/// An `<image>` element inside `<collection>`.
class LeicaScnImage {
  final String name;
  final String uuid;
  final String? creationDate;
  final String? deviceModel;
  final String? deviceVersion;
  final int viewSizeX; // nm
  final int viewSizeY; // nm
  final int viewOffsetX; // nm
  final int viewOffsetY; // nm
  final int viewSpacingZ; // nm
  final String? objective;
  final String? numericalAperture;
  final String? illuminationSource;
  final List<LeicaScnChannelDef> channels;
  final int pixelsSizeX;
  final int pixelsSizeY;
  final List<LeicaScnDimension> dimensions;

  const LeicaScnImage({
    required this.name,
    required this.uuid,
    this.creationDate,
    this.deviceModel,
    this.deviceVersion,
    required this.viewSizeX,
    required this.viewSizeY,
    required this.viewOffsetX,
    required this.viewOffsetY,
    this.viewSpacingZ = 0,
    this.objective,
    this.numericalAperture,
    this.illuminationSource,
    required this.channels,
    required this.pixelsSizeX,
    required this.pixelsSizeY,
    required this.dimensions,
  });

  /// Returns true if this image represents a whole-slide macro overview.
  bool isMacro(LeicaScnCollection collection) {
    final lowerName = name.toLowerCase();
    if (lowerName == 'macro' ||
        lowerName == 'overview' ||
        lowerName.contains('macro') ||
        lowerName.contains('overview')) {
      return true;
    }

    if (collection.sizeX > 0 && collection.sizeY > 0 && viewSizeX > 0 && viewSizeY > 0) {
      final diffX = (viewSizeX - collection.sizeX).abs() / collection.sizeX;
      final diffY = (viewSizeY - collection.sizeY).abs() / collection.sizeY;
      final offX = viewOffsetX.abs() / collection.sizeX;
      final offY = viewOffsetY.abs() / collection.sizeY;
      // View covers the whole collection within ~2% tolerance
      if (diffX <= 0.02 && diffY <= 0.02 && offX <= 0.02 && offY <= 0.02) {
        return true;
      }
    }

    // Single low-resolution dimension covering near entire collection
    if (dimensions.length <= 1 && collection.sizeX > 0 && collection.sizeY > 0) {
      if (viewSizeX > 0 && viewSizeY > 0) {
        final diffX = (viewSizeX - collection.sizeX).abs() / collection.sizeX;
        final diffY = (viewSizeY - collection.sizeY).abs() / collection.sizeY;
        if (diffX <= 0.05 && diffY <= 0.05) return true;
      }
    }

    return false;
  }

  /// Returns true if this image represents a fluorescence / multiplex channel.
  bool get isFluorescence {
    final illum = illuminationSource?.toLowerCase() ?? '';
    if (illum.contains('fluorescen')) return true;
    if (illum == 'brightfield' || illum == 'transmission') return false;
    if (channels.length > 1) return true;
    for (final ch in channels) {
      if (ch.wavelength != null && ch.wavelength! > 0) return true;
      if (ch.color != null && ch.color != 0) return true;
    }
    return dimensions.any((d) => d.c > 0);
  }

  /// Checks if this image belongs to the same physical view/area as [other].
  bool sameView(LeicaScnImage other) {
    if (viewSizeX > 0 && viewSizeY > 0 && other.viewSizeX > 0 && other.viewSizeY > 0) {
      final maxDim = math.max(
        math.max(viewSizeX, viewSizeY),
        math.max(other.viewSizeX, other.viewSizeY),
      );
      if (maxDim > 0) {
        final diffX = (viewSizeX - other.viewSizeX).abs() / maxDim;
        final diffY = (viewSizeY - other.viewSizeY).abs() / maxDim;
        final offX = (viewOffsetX - other.viewOffsetX).abs() / maxDim;
        final offY = (viewOffsetY - other.viewOffsetY).abs() / maxDim;
        return diffX <= 0.02 && diffY <= 0.02 && offX <= 0.02 && offY <= 0.02;
      }
    }

    // Fallback: compare max pixel resolution
    final maxThisX = dimensions.isNotEmpty ? dimensions.map((d) => d.sizeX).reduce(math.max) : pixelsSizeX;
    final maxThisY = dimensions.isNotEmpty ? dimensions.map((d) => d.sizeY).reduce(math.max) : pixelsSizeY;
    final maxOtherX = other.dimensions.isNotEmpty ? other.dimensions.map((d) => d.sizeX).reduce(math.max) : other.pixelsSizeX;
    final maxOtherY = other.dimensions.isNotEmpty ? other.dimensions.map((d) => d.sizeY).reduce(math.max) : other.pixelsSizeY;

    if (maxThisX > 0 && maxThisY > 0 && maxOtherX > 0 && maxOtherY > 0) {
      return (maxThisX == maxOtherX && maxThisY == maxOtherY);
    }

    return false;
  }

  static LeicaScnImage? fromXml(LeicaXmlElement el) {
    final name = el.attr('name') ?? '';
    final uuid = el.attr('uuid') ?? '';
    final creationDate = el.child('creationDate')?.text ?? el.attr('creationDate');

    final devEl = el.child('device');
    final devModel = devEl?.attr('model') ?? el.attr('deviceModel');
    final devVersion = devEl?.attr('version') ?? el.attr('deviceVersion');

    final viewEl = el.child('view');
    final viewSizeX = int.tryParse(viewEl?.attr('sizeX') ?? '0') ?? 0;
    final viewSizeY = int.tryParse(viewEl?.attr('sizeY') ?? '0') ?? 0;
    final viewOffsetX = int.tryParse(viewEl?.attr('offsetX') ?? '0') ?? 0;
    final viewOffsetY = int.tryParse(viewEl?.attr('offsetY') ?? '0') ?? 0;
    final viewSpacingZ = int.tryParse(viewEl?.attr('spacingZ') ?? '0') ?? 0;

    final scanSettings = el.child('scanSettings') ?? el.findDescendants('scanSettings').firstOrNull;
    final objSettings = scanSettings?.child('objectiveSettings') ?? el.findDescendants('objectiveSettings').firstOrNull;
    final objEl = objSettings?.child('objective') ?? el.findDescendants('objective').firstOrNull;
    final objective = objEl?.text.isNotEmpty == true
        ? objEl!.text
        : (objEl?.attr('configuration') ?? objSettings?.attr('objective'));

    final illumSettings = scanSettings?.child('illuminationSettings') ?? el.findDescendants('illuminationSettings').firstOrNull;
    final na = illumSettings?.attr('numericalAperture') ?? illumSettings?.child('numericalAperture')?.text;
    final illumSource = illumSettings?.child('illuminationSource')?.text ?? illumSettings?.attr('illuminationSource');

    final channelDefs = <LeicaScnChannelDef>[];
    if (illumSettings != null) {
      var chIdx = 0;
      for (final chEl in illumSettings.allChildren('channel')) {
        final def = LeicaScnChannelDef.fromXml(chEl, chIdx++);
        if (def != null) channelDefs.add(def);
      }
    }
    final chSettings = scanSettings?.child('channelSettings') ?? el.findDescendants('channelSettings').firstOrNull;
    if (chSettings != null) {
      var chIdx = channelDefs.length;
      for (final chEl in chSettings.allChildren('channel')) {
        final def = LeicaScnChannelDef.fromXml(chEl, chIdx++);
        if (def != null) channelDefs.add(def);
      }
    }

    final pixelsEl = el.child('pixels');
    final pixX = int.tryParse(pixelsEl?.attr('sizeX') ?? '0') ?? 0;
    final pixY = int.tryParse(pixelsEl?.attr('sizeY') ?? '0') ?? 0;

    final dims = <LeicaScnDimension>[];
    if (pixelsEl != null) {
      for (final dimEl in pixelsEl.allChildren('dimension')) {
        final dim = LeicaScnDimension.fromXml(dimEl);
        if (dim != null) dims.add(dim);
      }
    }

    return LeicaScnImage(
      name: name,
      uuid: uuid,
      creationDate: creationDate,
      deviceModel: devModel,
      deviceVersion: devVersion,
      viewSizeX: viewSizeX,
      viewSizeY: viewSizeY,
      viewOffsetX: viewOffsetX,
      viewOffsetY: viewOffsetY,
      viewSpacingZ: viewSpacingZ,
      objective: objective,
      numericalAperture: na,
      illuminationSource: illumSource,
      channels: channelDefs,
      pixelsSizeX: pixX,
      pixelsSizeY: pixY,
      dimensions: dims,
    );
  }
}

/// Helper method to parse a hex or RGB color value.
int? parseColorValue(dynamic value) {
  if (value == null) return null;
  final s = value.toString().trim();
  if (s.isEmpty) return null;

  if (s.startsWith('#')) {
    final hex = s.substring(1);
    if (hex.length == 6) return int.tryParse(hex, radix: 16);
    if (hex.length == 8) return int.tryParse(hex.substring(2), radix: 16);
  }
  if (s.startsWith('0x') || s.startsWith('0X')) {
    final hex = s.substring(2);
    if (hex.length == 6) return int.tryParse(hex, radix: 16);
    if (hex.length == 8) return int.tryParse(hex.substring(2), radix: 16);
  }
  if (s.contains(',')) {
    final parts = s.split(',').map((p) => int.tryParse(p.trim())).whereType<int>().toList();
    if (parts.length >= 3) {
      return ((parts[0] & 0xFF) << 16) | ((parts[1] & 0xFF) << 8) | (parts[2] & 0xFF);
    }
  }
  return int.tryParse(s);
}

/// Infers channel display color from channel name or wavelength if color is not explicitly specified.
int inferChannelColor(String name, double? wavelength, int index) {
  final lower = name.toLowerCase();
  if (lower.contains('dapi') || lower.contains('hoechst') || lower.contains('dna') || lower.contains('blue')) {
    return 0x0000FF; // Blue
  }
  if (lower.contains('fitc') || lower.contains('gfp') || lower.contains('alexa 488') || lower.contains('green')) {
    return 0x00FF00; // Green
  }
  if (lower.contains('tritc') || lower.contains('rfp') || lower.contains('cy3') || lower.contains('alexa 568') || lower.contains('orange')) {
    return 0xFF8000; // Orange
  }
  if (lower.contains('cy5') || lower.contains('alexa 647') || lower.contains('red') || lower.contains('texas red')) {
    return 0xFF0000; // Red
  }
  if (lower.contains('cy7') || lower.contains('magenta')) {
    return 0xFF00FF; // Magenta
  }
  if (lower.contains('yellow') || lower.contains('yfp')) {
    return 0xFFFF00; // Yellow
  }
  if (lower.contains('cyan') || lower.contains('cfp')) {
    return 0x00FFFF; // Cyan
  }

  if (wavelength != null && wavelength > 0) {
    if (wavelength < 490) return 0x0000FF;
    if (wavelength <= 560) return 0x00FF00;
    if (wavelength <= 600) return 0xFF8000;
    return 0xFF0000;
  }

  const defaultPalette = [
    0x0000FF, // Blue
    0x00FF00, // Green
    0xFF0000, // Red
    0x00FFFF, // Cyan
    0xFF00FF, // Magenta
    0xFFFF00, // Yellow
    0xFFA500, // Orange
  ];
  return defaultPalette[index % defaultPalette.length];
}
