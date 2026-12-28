import 'dart:io';
import 'dart:ui' show Size;

import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/pages/editor/editor.dart';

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
