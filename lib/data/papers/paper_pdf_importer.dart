import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/pages/editor/editor.dart';

/// Identifiers extracted from a local PDF's filename or header bytes so
/// `sync_server` can look up official metadata from arXiv / Crossref.
class ExtractedPaperIdentifiers {
  const ExtractedPaperIdentifiers({
    this.arxivId,
    this.doi,
    this.title,
  });

  final String? arxivId;
  final String? doi;
  final String? title;
}

/// Scans [filename] and the first 256 KB of [pdfPath] for an arXiv ID, DOI,
/// or embedded PDF `/Title` metadata entry.
Future<ExtractedPaperIdentifiers> extractPaperIdentifiers({
  required String pdfPath,
  required String filename,
}) async {
  final arxivRe = RegExp(r'\b(\d{4}\.\d{4,5})(?:v\d+)?\b');
  final doiRe = RegExp(r'\b(10\.\d{4,9}/[-._;()/:A-Za-z0-9]+)\b');

  var arxivId = arxivRe.firstMatch(filename)?.group(1);
  var doi = doiRe
      .firstMatch(filename)
      ?.group(1)
      ?.replaceAll(RegExp(r'[.,;)]+$'), '');
  String? title;

  try {
    final file = File(pdfPath);
    final raf = await file.open();
    try {
      final length = await raf.length();
      final headLen = length < 262144 ? length : 262144;
      final headBytes = await raf.read(headLen);
      final chunks = <String>[latin1.decode(headBytes, allowInvalid: true)];

      // Many PDFs place their `/Info` dictionary (`/Title`) near EOF.
      if (length > headLen) {
        final tailLen = (length - headLen) < 65536 ? (length - headLen) : 65536;
        await raf.setPosition(length - tailLen);
        final tailBytes = await raf.read(tailLen);
        chunks.add(latin1.decode(tailBytes, allowInvalid: true));
      }

      for (final text in chunks) {
        arxivId ??= RegExp(
          r'arXiv[:\s]+(\d{4}\.\d{4,5})(?:v\d+)?',
          caseSensitive: false,
        ).firstMatch(text)?.group(1);

        doi ??= doiRe
            .firstMatch(text)
            ?.group(1)
            ?.replaceAll(RegExp(r'[.,;)]+$'), '');

        if (title == null) {
          final titleMatch = RegExp(
            r'/Title\s*\(([^()]{3,200})\)',
          ).firstMatch(text);
          final rawTitle = titleMatch?.group(1)?.trim();
          final looksBinaryOrGarbage =
              rawTitle != null &&
              (rawTitle.contains('\x00') ||
                  rawTitle.startsWith('\xFE\xFF') ||
                  rawTitle.startsWith('\xFF\xFE') ||
                  RegExp(r'[\x00-\x1F\x7F]').hasMatch(rawTitle));
          if (rawTitle != null &&
              rawTitle.isNotEmpty &&
              !looksBinaryOrGarbage &&
              !RegExp(
                r'^Microsoft Word|^untitled|^doi|\.(?:tiff?|png|jpe?g|gif|bmp|eps|ps|dvi|pdf|docx?)$',
                caseSensitive: false,
              ).hasMatch(rawTitle)) {
            title = rawTitle;
          }
        }
      }
    } finally {
      await raf.close();
    }
  } catch (_) {
    // Best-effort metadata scan; fall back to filename on server.
  }

  return ExtractedPaperIdentifiers(
    arxivId: arxivId,
    doi: doi,
    title: title,
  );
}

/// Imports a local PDF file directly into a new Saber `.sbn2` note without
/// opening the interactive editor UI (used for bulk paper imports).
Future<bool> importPdfFileToSaberNote({
  required String pdfPath,
  required String notePath,
}) async {
  final coreInfo = await EditorCoreInfo.loadFromFilePath(notePath);
  try {
    final pdfDocument = await coreInfo.assetCache.pdfDocumentCache.load(
      pdfPath,
    );
    if (pdfDocument.pages.isEmpty) {
      return false;
    }

    final pdfFile = File(pdfPath);
    for (var i = 0; i < pdfDocument.pages.length; i++) {
      final pdfPage = pdfDocument.pages[i];
      final pageSize = EditorPage.normalizePageSize(
        pdfPage.width,
        pdfPage.height,
      );
      final page = EditorPage(
        size: pageSize,
        backgroundImage: PdfEditorImage(
          id: coreInfo.nextImageId++,
          pdfBytes: null,
          pdfFile: pdfFile,
          pdfPage: pdfPage.pageNumber - 1,
          pageIndex: i,
          pageSize: pageSize,
          naturalSize: Size(pdfPage.width, pdfPage.height),
          onMoveImage: null,
          onDeleteImage: null,
          onMiscChange: null,
          onLoad: () {},
          assetCache: coreInfo.assetCache,
        ),
      );
      coreInfo.pages.add(page);
    }

    final filePath = notePath + Editor.extension;
    final (bson, assets) = coreInfo.saveToBinary(currentPageIndex: 0);
    await Future.wait([
      FileManager.writeFile(filePath, bson, awaitWrite: true),
      for (var i = 0; i < assets.length; i++)
        assets.getBytes(i).then(
          (bytes) => FileManager.writeFile(
            '$filePath.$i',
            bytes,
            awaitWrite: true,
          ),
        ),
    ]);
    return true;
  } finally {
    coreInfo.dispose();
  }
}
