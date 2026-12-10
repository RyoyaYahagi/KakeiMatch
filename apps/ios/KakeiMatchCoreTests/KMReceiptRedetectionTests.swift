import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import Vision
@testable import KakeiMatchCore

/// Unit test suite for PR-5 ("見落としの再検知"):
/// - Tiled barcode fallback (`barcodeTiles`, `mapNormalizedRectFromCrop`, `detectBarcodes`)
/// - Uncovered dark ink band detection (`GrayscaleRaster`, `makeGrayscaleRaster`, `detectUncoveredInkBands`)
/// - Novel re-OCR filtering & additive-only merge (`filterNovelReOCRObservations`, `mergeAdditiveTextRegions`)
/// - End-to-end redetection in `detect(_:allowRedetection:recognizeText:detectBarcodes:)` and `redactWithDiagnostics`
///
/// Expected shared API contract on `KMVisionRedactor`:
/// - `struct BarcodeTile: Sendable, Equatable { let cropRect: CGRect }`
/// - `static let barcodeTileMaxCount: Int` (4)
/// - `static let barcodeTileOverlapRatio: CGFloat` (0.20)
/// - `static let barcodeTileMinSidePx: Int` (320)
/// - `static func barcodeTiles(imageWidth: Int, imageHeight: Int, overlapRatio: CGFloat = ..., maxTiles: Int = ..., minTileSidePx: Int = ...) -> [BarcodeTile]`
/// - `static func mapNormalizedRectFromCrop(_ rect: CGRect, cropRect: CGRect, imageWidth: Int, imageHeight: Int) -> CGRect?`
/// - `static func detectBarcodes(on image: CGImage, allowTiledFallback: Bool = true, runDetector: @Sendable (CGImage) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)] = ...) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)]`
/// - `struct GrayscaleRaster: Sendable { ... }`
/// - `static func makeGrayscaleRaster(from image: CGImage) -> GrayscaleRaster?`
/// - `struct InkBandConfig: Sendable, Equatable { init(...) }`
/// - `struct InkBandCandidate: Sendable, Equatable { let cropRect: CGRect; let normalizedRect: CGRect; ... }`
/// - `static let inkBandMaxCount: Int` (3)
/// - `static func detectUncoveredInkBands(in raster: GrayscaleRaster, coveredBoxes: [CGRect], scanXRangeNormalized: ClosedRange<CGFloat> = ..., medianCharHeight: CGFloat? = nil, config: InkBandConfig = ...) -> [InkBandCandidate]`
/// - `static func filterNovelReOCRObservations(_ candidates: [KMOCRLineObservation], existing: [KMOCRLineObservation], iouThreshold: CGFloat = ...) -> [KMOCRLineObservation]`
/// - `static func mergeAdditiveTextRegions(primary: KMRedactionDetection, combined: KMRedactionDetection) -> KMRedactionDetection`
/// - `static func detect(_ image: CGImage, allowRedetection: Bool = true, recognizeText: @Sendable (CGImage) async throws -> [KMOCRLineObservation] = ..., detectBarcodes: @Sendable (CGImage, Bool) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)] = ...) async throws -> Detection`
struct KMReceiptRedetectionTests {

    // MARK: - 1. Barcode Tiling (`barcodeTiles`)

    @Test
    func barcodeTileConstantsMatchContract() {
        #expect(KMVisionRedactor.barcodeTileMaxCount == 4)
        #expect(abs(KMVisionRedactor.barcodeTileOverlapRatio - 0.20) < 1e-9)
        #expect(KMVisionRedactor.barcodeTileMinSidePx == 320)
    }

    @Test(arguments: [
        (1800, 3200),
        (1000, 3200),
        (640, 3200),
        (3200, 1000),
        (2000, 2000),
    ])
    func barcodeTilesCoverFullAreaWithRequiredOverlapAndCap(_ width: Int, _ height: Int) {
        let overlapRatio = KMVisionRedactor.barcodeTileOverlapRatio
        let maxTiles = KMVisionRedactor.barcodeTileMaxCount
        let minSidePx = KMVisionRedactor.barcodeTileMinSidePx

        let tiles: [KMVisionRedactor.BarcodeTile] = KMVisionRedactor.barcodeTiles(
            imageWidth: width,
            imageHeight: height,
            overlapRatio: overlapRatio,
            maxTiles: maxTiles,
            minTileSidePx: minSidePx
        )

        #expect(tiles.count >= 2, "Expected tiling for \(width)x\(height)")
        #expect(tiles.count <= maxTiles, "Tile count \(tiles.count) exceeds cap \(maxTiles)")

        let fullBounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        for tile in tiles {
            let r = tile.cropRect
            #expect(!r.isEmpty && !r.isNull && !r.isInfinite)
            #expect(r.minX >= fullBounds.minX - 1e-6 && r.maxX <= fullBounds.maxX + 1e-6)
            #expect(r.minY >= fullBounds.minY - 1e-6 && r.maxY <= fullBounds.maxY + 1e-6)
            #expect(r.width >= CGFloat(minSidePx) - 1e-6)
            #expect(r.height >= CGFloat(minSidePx) - 1e-6)
        }

        // Verify 100% gap-free 2D coverage via elementary grid cells formed by all tile edges.
        let xs = Self.uniqueSortedEdges(tiles.flatMap { [$0.cropRect.minX, $0.cropRect.maxX] })
        let ys = Self.uniqueSortedEdges(tiles.flatMap { [$0.cropRect.minY, $0.cropRect.maxY] })
        #expect(abs((xs.first ?? -1) - 0) <= 1e-6)
        #expect(abs((xs.last ?? -1) - CGFloat(width)) <= 1e-6)
        #expect(abs((ys.first ?? -1) - 0) <= 1e-6)
        #expect(abs((ys.last ?? -1) - CGFloat(height)) <= 1e-6)

        for i in 0..<(xs.count - 1) {
            for j in 0..<(ys.count - 1) {
                let midpoint = CGPoint(x: (xs[i] + xs[i + 1]) * 0.5, y: (ys[j] + ys[j + 1]) * 0.5)
                #expect(
                    tiles.contains { $0.cropRect.contains(midpoint) },
                    "Uncovered gap at \(midpoint) for \(width)x\(height)"
                )
            }
        }

        // Verify adjacent overlap >= overlapRatio along every tiled axis.
        var checkedAdjacentPair = false

        let rowKeys = Self.uniqueSortedEdges(tiles.map(\.cropRect.minY))
        for rowY in rowKeys {
            let rowTiles = tiles
                .map(\.cropRect)
                .filter { abs($0.minY - rowY) <= 1.0 }
                .sorted { $0.minX < $1.minX }
            if rowTiles.count >= 2 {
                for idx in 0..<(rowTiles.count - 1) {
                    let overlapX = rowTiles[idx].maxX - rowTiles[idx + 1].minX
                    let minWidth = min(rowTiles[idx].width, rowTiles[idx + 1].width)
                    #expect(
                        overlapX >= minWidth * overlapRatio - 1.0,
                        "Horizontal overlap \(overlapX) < \(minWidth * overlapRatio) for \(width)x\(height)"
                    )
                    checkedAdjacentPair = true
                }
            }
        }

        let colKeys = Self.uniqueSortedEdges(tiles.map(\.cropRect.minX))
        for colX in colKeys {
            let colTiles = tiles
                .map(\.cropRect)
                .filter { abs($0.minX - colX) <= 1.0 }
                .sorted { $0.minY < $1.minY }
            if colTiles.count >= 2 {
                for idx in 0..<(colTiles.count - 1) {
                    let overlapY = colTiles[idx].maxY - colTiles[idx + 1].minY
                    let minHeight = min(colTiles[idx].height, colTiles[idx + 1].height)
                    #expect(
                        overlapY >= minHeight * overlapRatio - 1.0,
                        "Vertical overlap \(overlapY) < \(minHeight * overlapRatio) for \(width)x\(height)"
                    )
                    checkedAdjacentPair = true
                }
            }
        }

        #expect(checkedAdjacentPair, "Expected at least one adjacent overlapping tile pair")
    }

    @Test
    func barcodeTilesReturnsEmptyForTinyImage() {
        let tiles = KMVisionRedactor.barcodeTiles(
            imageWidth: 300,
            imageHeight: 500,
            overlapRatio: KMVisionRedactor.barcodeTileOverlapRatio,
            maxTiles: KMVisionRedactor.barcodeTileMaxCount,
            minTileSidePx: KMVisionRedactor.barcodeTileMinSidePx
        )
        #expect(tiles.isEmpty)
    }

    // MARK: - 2. Crop-to-Full Coordinate Inverse Mapping (`mapNormalizedRectFromCrop`)

    @Test
    func mapNormalizedRectFromCropConvertsTopBottomAndBottomRightTilesAccurately() throws {
        let tol: CGFloat = 1e-5

        // Top tile of 1000x2000: CGImage cropRect (top-left origin) = (0, 0, 1000, 1000) -> Vision y in [0.5, 1.0].
        let topMapped = try #require(KMVisionRedactor.mapNormalizedRectFromCrop(
            CGRect(x: 0.10, y: 0.20, width: 0.40, height: 0.30),
            cropRect: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            imageWidth: 1000,
            imageHeight: 2000
        ))
        Self.expectRectApproximatelyEqual(topMapped, CGRect(x: 0.10, y: 0.60, width: 0.40, height: 0.15), tolerance: tol)

        // Bottom tile of 1000x2000: CGImage cropRect = (0, 1000, 1000, 1000) -> Vision y in [0.0, 0.5].
        let bottomMapped = try #require(KMVisionRedactor.mapNormalizedRectFromCrop(
            CGRect(x: 0.10, y: 0.20, width: 0.40, height: 0.30),
            cropRect: CGRect(x: 0, y: 1000, width: 1000, height: 1000),
            imageWidth: 1000,
            imageHeight: 2000
        ))
        Self.expectRectApproximatelyEqual(bottomMapped, CGRect(x: 0.10, y: 0.10, width: 0.40, height: 0.15), tolerance: tol)

        // Bottom-right tile of 2000x2000 with overlap: cropRect = (900, 900, 1100, 1100).
        // x: [900 + 0.2*1100, 900 + 0.7*1100] / 2000 = [0.56, 0.835] (w=0.275)
        // y: 1 - (900 + (1 - [0.1, 0.5])*1100) / 2000 = [0.055, 0.275] (h=0.22)
        let bottomRightMapped = try #require(KMVisionRedactor.mapNormalizedRectFromCrop(
            CGRect(x: 0.20, y: 0.10, width: 0.50, height: 0.40),
            cropRect: CGRect(x: 900, y: 900, width: 1100, height: 1100),
            imageWidth: 2000,
            imageHeight: 2000
        ))
        Self.expectRectApproximatelyEqual(
            bottomRightMapped,
            CGRect(x: 0.56, y: 0.055, width: 0.275, height: 0.22),
            tolerance: tol
        )
    }

    @Test
    func mapNormalizedRectFromCropClampsOutOfBoundsAndReturnsNilForEmpty() throws {
        let tol: CGFloat = 1e-5

        // Oversized rect exceeding tile & image bounds clamps cleanly to [0, 1] x [0, 1].
        let clamped = try #require(KMVisionRedactor.mapNormalizedRectFromCrop(
            CGRect(x: -0.25, y: -0.20, width: 1.50, height: 1.40),
            cropRect: CGRect(x: 0, y: 1000, width: 1000, height: 1000),
            imageWidth: 1000,
            imageHeight: 2000
        ))
        #expect(clamped.minX >= 0 && clamped.maxX <= 1)
        #expect(clamped.minY >= 0 && clamped.maxY <= 1)
        Self.expectRectApproximatelyEqual(clamped, CGRect(x: 0, y: 0, width: 1.0, height: 0.6), tolerance: tol)

        // Empty, null, infinite, or completely out-of-frame rectangles return nil.
        let crop = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        #expect(KMVisionRedactor.mapNormalizedRectFromCrop(.zero, cropRect: crop, imageWidth: 1000, imageHeight: 2000) == nil)
        #expect(KMVisionRedactor.mapNormalizedRectFromCrop(.null, cropRect: crop, imageWidth: 1000, imageHeight: 2000) == nil)
        #expect(KMVisionRedactor.mapNormalizedRectFromCrop(.infinite, cropRect: crop, imageWidth: 1000, imageHeight: 2000) == nil)
        #expect(KMVisionRedactor.mapNormalizedRectFromCrop(
            CGRect(x: 0.2, y: 0.2, width: 0, height: 0.2),
            cropRect: crop,
            imageWidth: 1000,
            imageHeight: 2000
        ) == nil)
        #expect(KMVisionRedactor.mapNormalizedRectFromCrop(
            CGRect(x: 1.5, y: 0.2, width: 0.2, height: 0.2),
            cropRect: crop,
            imageWidth: 1000,
            imageHeight: 2000
        ) == nil)
    }

    // MARK: - 3. Tiled Barcode Fallback (`detectBarcodes`)

    @Test(arguments: [1, 2])
    func detectBarcodesSkipsTilesWhenWholeImageAlreadyFoundBarcode(hitAtCall: Int) async throws {
        let image = try Self.makeSyntheticImage(width: 1000, height: 2400) { _ in }
        let existingRect = CGRect(x: 0.20, y: 0.40, width: 0.50, height: 0.08)
        let callCount = LockedBox(0)

        let found = try await KMVisionRedactor.detectBarcodes(
            on: image,
            allowTiledFallback: true
        ) { _ in
            let callIndex = callCount.withLock { value -> Int in
                value += 1
                return value
            }
            if callIndex == hitAtCall {
                return [(rect: existingRect, symbology: .code128)]
            }
            return []
        }

        // Only 1.0x, 0.5x, 0.25x whole-image passes run; 0 tile calls.
        #expect(callCount.get() == 3)
        #expect(found.count == 1)
        Self.expectRectApproximatelyEqual(found[0].rect, existingRect, tolerance: 1e-5)
        #expect(found[0].symbology == .code128)
    }

    @Test
    func detectBarcodesRunsTiledFallbackWhenWholeImageFindsNoneAndMapsCoordinatesBack() async throws {
        let width = 1000
        let height = 2400
        let image = try Self.makeSyntheticImage(width: width, height: height) { _ in }
        let tiles = KMVisionRedactor.barcodeTiles(imageWidth: width, imageHeight: height)
        #expect(!tiles.isEmpty && tiles.count <= KMVisionRedactor.barcodeTileMaxCount)

        let targetTileIndex = tiles.count - 1
        let targetTile = tiles[targetTileIndex]
        let localRect = CGRect(x: 0.25, y: 0.30, width: 0.50, height: 0.16)
        let expectedFullRect = try #require(KMVisionRedactor.mapNormalizedRectFromCrop(
            localRect,
            cropRect: targetTile.cropRect,
            imageWidth: width,
            imageHeight: height
        ))

        let callCount = LockedBox(0)
        let found = try await KMVisionRedactor.detectBarcodes(
            on: image,
            allowTiledFallback: true
        ) { _ in
            let index = callCount.withLock { value -> Int in
                value += 1
                return value
            }
            // Calls 1..3 are 1.0x, 0.5x, 0.25x; calls 4... are tiles 0..<(tiles.count).
            if index == 3 + targetTileIndex + 1 {
                return [(rect: localRect, symbology: .code128)]
            }
            return []
        }

        let totalCalls = callCount.get()
        let tileCalls = totalCalls - 3
        #expect(tileCalls == tiles.count)
        #expect(tileCalls <= KMVisionRedactor.barcodeTileMaxCount)
        #expect(found.count == 1)
        Self.expectRectApproximatelyEqual(found[0].rect, expectedFullRect, tolerance: 1e-4)
        #expect(found[0].symbology == .code128)
    }

    @Test
    func detectBarcodesUnionsDuplicateDetectionAcrossAdjacentTiles() async throws {
        let width = 1000
        let height = 2400
        let image = try Self.makeSyntheticImage(width: width, height: height) { _ in }
        let tiles = KMVisionRedactor.barcodeTiles(imageWidth: width, imageHeight: height)
        try #require(tiles.count >= 2)

        // Place a barcode inside the vertical overlap between tile 0 and tile 1.
        let tile0 = tiles[0].cropRect
        let tile1 = tiles[1].cropRect
        let overlapTopPx = max(tile0.minY, tile1.minY)
        let overlapBottomPx = min(tile0.maxY, tile1.maxY)
        #expect(overlapBottomPx > overlapTopPx + 40)

        let midTopLeftY = (overlapTopPx + overlapBottomPx) * 0.5
        let barHeightPx: CGFloat = 40
        // Slight horizontal offset between tile 0 and tile 1 detections (IoU > 0.2) to verify union merge.
        let fullA = Self.topLeftPixelRectToVisionNormalized(
            CGRect(x: 220, y: midTopLeftY - barHeightPx * 0.5, width: 460, height: barHeightPx),
            imageWidth: width,
            imageHeight: height
        )
        let fullB = Self.topLeftPixelRectToVisionNormalized(
            CGRect(x: 260, y: midTopLeftY - barHeightPx * 0.5, width: 460, height: barHeightPx),
            imageWidth: width,
            imageHeight: height
        )
        let localInTile0 = Self.visionNormalizedToCropNormalized(fullA, cropRect: tile0, imageWidth: width, imageHeight: height)
        let localInTile1 = Self.visionNormalizedToCropNormalized(fullB, cropRect: tile1, imageWidth: width, imageHeight: height)

        let callCount = LockedBox(0)
        let found = try await KMVisionRedactor.detectBarcodes(
            on: image,
            allowTiledFallback: true
        ) { _ in
            let index = callCount.withLock { value -> Int in
                value += 1
                return value
            }
            switch index {
            case 4: return [(rect: localInTile0, symbology: .code128)]
            case 5: return [(rect: localInTile1, symbology: .code128)]
            default: return []
            }
        }

        #expect(found.count == 1)
        let expectedUnion = fullA.union(fullB)
        Self.expectRectApproximatelyEqual(found[0].rect, expectedUnion, tolerance: 1e-3)
    }

    @Test
    func detectBarcodesDoesNotRunTilesWhenFallbackDisabled() async throws {
        let image = try Self.makeSyntheticImage(width: 1000, height: 2400) { _ in }
        let callCount = LockedBox(0)

        let found = try await KMVisionRedactor.detectBarcodes(
            on: image,
            allowTiledFallback: false
        ) { _ in
            callCount.withLock { $0 += 1 }
            return []
        }

        #expect(callCount.get() == 3)
        #expect(found.isEmpty)
    }

    // MARK: - 4. Uncovered Ink Band Detection (`detectUncoveredInkBands`)

    @Test
    func inkBandMaxCountMatchesContract() {
        #expect(KMVisionRedactor.inkBandMaxCount == 3)
    }

    @Test
    func detectUncoveredInkBandsSkipsCoveredLinesAndDetectsUncoveredLineOnly() throws {
        let width = 600
        let height = 800
        // Vision bottom-left pixel coordinates: covered line near top, uncovered line near bottom.
        let coveredLinePx = CGRect(x: 90, y: 600, width: 320, height: 24)
        let uncoveredLinePx = CGRect(x: 90, y: 180, width: 320, height: 24)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLikeInkLine(in: context, rect: coveredLinePx)
            Self.drawTextLikeInkLine(in: context, rect: uncoveredLinePx)
        }
        let raster: KMVisionRedactor.GrayscaleRaster = try #require(KMVisionRedactor.makeGrayscaleRaster(from: image))
        let coveredBox = Self.pixelRectToVisionNormalized(coveredLinePx, imageWidth: width, imageHeight: height)
        let uncoveredBox = Self.pixelRectToVisionNormalized(uncoveredLinePx, imageWidth: width, imageHeight: height)

        let bands: [KMVisionRedactor.InkBandCandidate] = KMVisionRedactor.detectUncoveredInkBands(
            in: raster,
            coveredBoxes: [coveredBox],
            scanXRangeNormalized: 0.0...1.0,
            medianCharHeight: 24.0 / CGFloat(height),
            config: KMVisionRedactor.InkBandConfig()
        )

        #expect(bands.count == 1)
        let band = try #require(bands.first)
        #expect(!band.normalizedRect.intersection(uncoveredBox).isEmpty)
        #expect(band.normalizedRect.intersection(coveredBox).isEmpty)
    }

    @Test
    func detectUncoveredInkBandsExcludesSolidBlackBarsAndHorizontalRules() throws {
        let width = 600
        let height = 800
        // Solid black >= 80% width horizontal divider and already-redacted solid black PII bar.
        let horizontalRulePx = CGRect(x: 30, y: 640, width: 540, height: 6)    // 90% width
        let redactedPiiBarPx = CGRect(x: 45, y: 400, width: 510, height: 32)   // 85% width

        let solidOnlyImage = try Self.makeSyntheticImage(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(horizontalRulePx)
            context.fill(redactedPiiBarPx)
        }
        let solidOnlyRaster = try #require(KMVisionRedactor.makeGrayscaleRaster(from: solidOnlyImage))
        let solidOnlyBands = KMVisionRedactor.detectUncoveredInkBands(
            in: solidOnlyRaster,
            coveredBoxes: [],
            scanXRangeNormalized: 0.0...1.0,
            medianCharHeight: 24.0 / CGFloat(height),
            config: KMVisionRedactor.InkBandConfig()
        )
        #expect(solidOnlyBands.isEmpty)

        // When a genuine text-like uncovered line is also present, only the text-like line is returned.
        let genuineTextPx = CGRect(x: 90, y: 140, width: 300, height: 24)
        let mixedImage = try Self.makeSyntheticImage(width: width, height: height) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(horizontalRulePx)
            context.fill(redactedPiiBarPx)
            Self.drawTextLikeInkLine(in: context, rect: genuineTextPx)
        }
        let mixedRaster = try #require(KMVisionRedactor.makeGrayscaleRaster(from: mixedImage))
        let mixedBands = KMVisionRedactor.detectUncoveredInkBands(
            in: mixedRaster,
            coveredBoxes: [],
            scanXRangeNormalized: 0.0...1.0,
            medianCharHeight: 24.0 / CGFloat(height),
            config: KMVisionRedactor.InkBandConfig()
        )
        let genuineNorm = Self.pixelRectToVisionNormalized(genuineTextPx, imageWidth: width, imageHeight: height)
        let ruleNorm = Self.pixelRectToVisionNormalized(horizontalRulePx, imageWidth: width, imageHeight: height)
        let piiBarNorm = Self.pixelRectToVisionNormalized(redactedPiiBarPx, imageWidth: width, imageHeight: height)
        #expect(mixedBands.count == 1)
        #expect(!mixedBands[0].normalizedRect.intersection(genuineNorm).isEmpty)
        #expect(mixedBands.allSatisfy { $0.normalizedRect.intersection(ruleNorm).isEmpty })
        #expect(mixedBands.allSatisfy { $0.normalizedRect.intersection(piiBarNorm).isEmpty })
    }

    @Test
    func detectUncoveredInkBandsCapsAtMaxCountAndPrioritizesHeaderAndFooter() throws {
        let width = 600
        let height = 1000
        let headerPx = CGRect(x: 90, y: 900, width: 320, height: 24)      // Vision y = 0.90..0.924 (header)
        let upperMidPx = CGRect(x: 90, y: 700, width: 320, height: 24)    // Vision y = 0.70..0.724
        let centerPx = CGRect(x: 90, y: 500, width: 320, height: 24)      // Vision y = 0.50..0.524
        let lowerMidPx = CGRect(x: 90, y: 300, width: 320, height: 24)    // Vision y = 0.30..0.324
        let footerPx = CGRect(x: 90, y: 80, width: 320, height: 24)       // Vision y = 0.08..0.104 (footer)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            for rect in [headerPx, upperMidPx, centerPx, lowerMidPx, footerPx] {
                Self.drawTextLikeInkLine(in: context, rect: rect)
            }
        }
        let raster = try #require(KMVisionRedactor.makeGrayscaleRaster(from: image))
        let bands = KMVisionRedactor.detectUncoveredInkBands(
            in: raster,
            coveredBoxes: [],
            scanXRangeNormalized: 0.0...1.0,
            medianCharHeight: 24.0 / CGFloat(height),
            config: KMVisionRedactor.InkBandConfig()
        )

        #expect(bands.count == KMVisionRedactor.inkBandMaxCount)
        let headerNorm = Self.pixelRectToVisionNormalized(headerPx, imageWidth: width, imageHeight: height)
        let footerNorm = Self.pixelRectToVisionNormalized(footerPx, imageWidth: width, imageHeight: height)
        #expect(bands.contains { !$0.normalizedRect.intersection(headerNorm).isEmpty }, "Expected header band to be prioritized")
        #expect(bands.contains { !$0.normalizedRect.intersection(footerNorm).isEmpty }, "Expected footer band to be prioritized")
    }

    // MARK: - 5. Re-OCR Filtering, Additive Merge, `detect`, and `redactWithDiagnostics`

    @Test
    func filterNovelReOCRObservationsDropsOverlappingAndKeepsNovel() {
        let existing = [
            KMOCRLineObservation(text: "Synthetic Market", confidence: 0.99, boundingBox: CGRect(x: 0.10, y: 0.80, width: 0.50, height: 0.04)),
        ]
        let duplicate = KMOCRLineObservation(
            text: "Synthetic Market",
            confidence: 0.95,
            boundingBox: CGRect(x: 0.11, y: 0.80, width: 0.49, height: 0.04)
        )
        let novel = KMOCRLineObservation(
            text: "TEL 06-1234-5678",
            confidence: 0.94,
            boundingBox: CGRect(x: 0.12, y: 0.12, width: 0.45, height: 0.04)
        )

        let filtered = KMVisionRedactor.filterNovelReOCRObservations(
            [duplicate, novel],
            existing: existing,
            iouThreshold: 0.30
        )
        #expect(filtered.count == 1)
        #expect(filtered[0].text == "TEL 06-1234-5678")
    }

    @Test
    func mergeAdditiveTextRegionsPreservesPrimaryMasksAndAppendsNovelOnes() {
        let primaryBox = CGRect(x: 0.10, y: 0.70, width: 0.35, height: 0.04)
        let shrunkInCombined = CGRect(x: 0.15, y: 0.70, width: 0.20, height: 0.04)
        let novelPhoneBox = CGRect(x: 0.12, y: 0.12, width: 0.40, height: 0.04)

        let primary = KMRedactionDetection(
            regions: [primaryBox],
            regionObservationLines: [primaryBox],
            lines: [primaryBox],
            protectedRegions: [],
            unmaskedDigitCandidates: [],
            medianCharHeight: 0.04,
            lineTexts: ["会員番号: 123456"],
            regionRules: [.labelInline],
            regionTexts: ["123456"]
        )
        let combined = KMRedactionDetection(
            regions: [shrunkInCombined, novelPhoneBox],
            regionObservationLines: [shrunkInCombined, novelPhoneBox],
            lines: [shrunkInCombined, novelPhoneBox],
            protectedRegions: [],
            unmaskedDigitCandidates: [],
            medianCharHeight: 0.04,
            lineTexts: ["会員番号: 123456", "TEL 06-1234-5678"],
            regionRules: [.labelInline, .postal],
            regionTexts: ["123456", "06-1234-5678"]
        )

        let merged = KMVisionRedactor.mergeAdditiveTextRegions(primary: primary, combined: combined)
        // Primary region must remain intact (never shrunk or dropped).
        #expect(merged.regions.contains { $0 == primaryBox })
        // Novel region from combined must be appended.
        #expect(merged.regions.contains { $0 == novelPhoneBox })
        #expect(merged.regionRules.contains(.labelInline))
        #expect(merged.regionRules.contains(.postal))
        #expect(merged.regions.count == merged.regionRules.count)
    }

    @Test
    func detectAddsPhoneFromUncoveredBandWithoutWeakeningPrimaryMasks() async throws {
        let width = 600
        let height = 800
        let topMemberPx = CGRect(x: 60, y: 640, width: 320, height: 28)
        let topHeaderPx = CGRect(x: 60, y: 710, width: 380, height: 28)
        let bottomPhonePx = CGRect(x: 80, y: 100, width: 340, height: 28)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLikeInkLine(in: context, rect: topHeaderPx)
            Self.drawTextLikeInkLine(in: context, rect: topMemberPx)
            Self.drawTextLikeInkLine(in: context, rect: bottomPhonePx)
        }

        let topObservations = [
            KMOCRLineObservation(
                text: "Synthetic Market 2026/12/09",
                confidence: 0.99,
                boundingBox: Self.pixelRectToVisionNormalized(topHeaderPx, imageWidth: width, imageHeight: height)
            ),
            KMOCRLineObservation(
                text: "会員番号: 123456",
                confidence: 0.99,
                boundingBox: Self.pixelRectToVisionNormalized(topMemberPx, imageWidth: width, imageHeight: height)
            ),
        ]

        let recognizeText: @Sendable (CGImage) async throws -> [KMOCRLineObservation] = { candidate in
            if candidate.width == width && candidate.height == height {
                return topObservations
            }
            return [
                KMOCRLineObservation(
                    text: "TEL 06-1234-5678",
                    confidence: 0.96,
                    boundingBox: CGRect(x: 0.10, y: 0.20, width: 0.65, height: 0.60)
                ),
            ]
        }

        let baseline = try await KMVisionRedactor.detect(
            image,
            allowRedetection: false,
            recognizeText: recognizeText,
            detectBarcodes: { _, _ in [] }
        )
        let redetected = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: recognizeText,
            detectBarcodes: { _, _ in [] }
        )

        #expect(!baseline.regions.isEmpty)
        // Additive-only: every baseline region is preserved without shrinking.
        for baseRegion in baseline.regions {
            #expect(redetected.regions.contains {
                $0.minX <= baseRegion.minX + 1e-5
                    && $0.minY <= baseRegion.minY + 1e-5
                    && $0.maxX >= baseRegion.maxX - 1e-5
                    && $0.maxY >= baseRegion.maxY - 1e-5
            })
        }
        // The bottom band's 10-digit number is added by the digit-count rule (phone numbers have no rule of their own).
        let bottomNorm = Self.pixelRectToVisionNormalized(bottomPhonePx, imageWidth: width, imageHeight: height)
        #expect(redetected.regions.count > baseline.regions.count)
        #expect(zip(redetected.regions, redetected.regionRules).contains { rect, rule in
            rule == .digitsLeadingZero10To11 && !rect.intersection(bottomNorm).isEmpty
        })
    }

    @Test
    func detectDoesNotAddMasksWhenBandReOCRFindsOnlyNonSensitiveText() async throws {
        let width = 600
        let height = 800
        let topHeaderPx = CGRect(x: 60, y: 710, width: 380, height: 28)
        let topMemberPx = CGRect(x: 60, y: 640, width: 320, height: 28)
        let bottomItemPx = CGRect(x: 80, y: 100, width: 300, height: 28)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLikeInkLine(in: context, rect: topHeaderPx)
            Self.drawTextLikeInkLine(in: context, rect: topMemberPx)
            Self.drawTextLikeInkLine(in: context, rect: bottomItemPx)
        }

        let topObservations = [
            KMOCRLineObservation(
                text: "Synthetic Market 2026/12/09",
                confidence: 0.99,
                boundingBox: Self.pixelRectToVisionNormalized(topHeaderPx, imageWidth: width, imageHeight: height)
            ),
            KMOCRLineObservation(
                text: "会員番号: 123456",
                confidence: 0.99,
                boundingBox: Self.pixelRectToVisionNormalized(topMemberPx, imageWidth: width, imageHeight: height)
            ),
        ]

        let bandCalls = LockedBox(0)
        let recognizeText: @Sendable (CGImage) async throws -> [KMOCRLineObservation] = { candidate in
            if candidate.width == width && candidate.height == height {
                return topObservations
            }
            bandCalls.withLock { $0 += 1 }
            return [
                KMOCRLineObservation(
                    text: "お茶 150円",
                    confidence: 0.97,
                    boundingBox: CGRect(x: 0.10, y: 0.20, width: 0.50, height: 0.60)
                ),
            ]
        }

        let baseline = try await KMVisionRedactor.detect(
            image,
            allowRedetection: false,
            recognizeText: recognizeText,
            detectBarcodes: { _, _ in [] }
        )
        let redetected = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: recognizeText,
            detectBarcodes: { _, _ in [] }
        )

        #expect(bandCalls.get() >= 1, "Expected band re-OCR to execute on uncovered ink band")
        #expect(redetected.regions == baseline.regions)
        #expect(redetected.regionRules == baseline.regionRules)
    }

    @Test
    func detectSkipsBandReOCRWhenAllowRedetectionIsFalse() async throws {
        let width = 600
        let height = 800
        let topHeaderPx = CGRect(x: 60, y: 710, width: 380, height: 28)
        let bottomUncoveredPx = CGRect(x: 80, y: 100, width: 340, height: 28)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLikeInkLine(in: context, rect: topHeaderPx)
            Self.drawTextLikeInkLine(in: context, rect: bottomUncoveredPx)
        }

        let ocrCallCount = LockedBox(0)
        let barcodeFallbackFlags = LockedBox<[Bool]>([])

        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: false,
            recognizeText: { _ in
                ocrCallCount.withLock { $0 += 1 }
                return [
                    KMOCRLineObservation(
                        text: "Synthetic Market 2026/12/09",
                        confidence: 0.99,
                        boundingBox: Self.pixelRectToVisionNormalized(topHeaderPx, imageWidth: width, imageHeight: height)
                    ),
                ]
            },
            detectBarcodes: { _, allowTiled in
                barcodeFallbackFlags.withLock { $0.append(allowTiled) }
                return []
            }
        )

        #expect(ocrCallCount.get() == 1)
        #expect(barcodeFallbackFlags.get() == [false])
        #expect(detection.regions.isEmpty)
    }

    @Test
    func redetectedBarcodeAndPhoneBandFlowThroughShapeMasksAndPixelGate() async throws {
        let width = 1000
        let height = 1600
        let topHeaderPx = CGRect(x: 80, y: 1440, width: 520, height: 34)
        let topTotalPx = CGRect(x: 80, y: 1360, width: 320, height: 34)
        let barcodePx = CGRect(x: 200, y: 620, width: 520, height: 100)
        let phoneBandPx = CGRect(x: 120, y: 140, width: 460, height: 34)

        let jpegData = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            Self.drawTextLikeInkLine(in: context, rect: topHeaderPx)
            Self.drawTextLikeInkLine(in: context, rect: topTotalPx)
            // Draw striped 1D barcode bars.
            context.setFillColor(gray: 0, alpha: 1)
            for x in stride(from: Int(barcodePx.minX), to: Int(barcodePx.maxX), by: 8) {
                context.fill(CGRect(x: x, y: Int(barcodePx.minY), width: 4, height: Int(barcodePx.height)))
            }
            Self.drawTextLikeInkLine(in: context, rect: phoneBandPx)
        }

        let tiles = KMVisionRedactor.barcodeTiles(imageWidth: width, imageHeight: height)
        let barcodeNorm = Self.pixelRectToVisionNormalized(barcodePx, imageWidth: width, imageHeight: height)
        let barcodeTileIdx = try #require(tiles.firstIndex { tile in
            let tileVision = Self.topLeftPixelRectToVisionNormalized(tile.cropRect, imageWidth: width, imageHeight: height)
            return tileVision.contains(barcodeNorm)
        })
        let barcodeLocal = Self.visionNormalizedToCropNormalized(
            barcodeNorm,
            cropRect: tiles[barcodeTileIdx].cropRect,
            imageWidth: width,
            imageHeight: height
        )

        let topObservations = [
            KMOCRLineObservation(
                text: "Synthetic Market 2026/12/09",
                confidence: 0.99,
                boundingBox: Self.pixelRectToVisionNormalized(topHeaderPx, imageWidth: width, imageHeight: height)
            ),
            KMOCRLineObservation(
                text: "TOTAL 1200",
                confidence: 0.99,
                boundingBox: Self.pixelRectToVisionNormalized(topTotalPx, imageWidth: width, imageHeight: height)
            ),
        ]

        let passCounter = LockedBox(0)
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(jpegData) { image in
            let pass = passCounter.withLock { value -> Int in
                value += 1
                return value
            }
            let allowRedetection = (pass == 1)
            let barcodeCallCounter = LockedBox(0)

            return try await KMVisionRedactor.detect(
                image,
                allowRedetection: allowRedetection,
                recognizeText: { candidate in
                    if candidate.width == width && candidate.height == height {
                        return topObservations
                    }
                    // Band crop during Pass 0 reveals the missed phone number.
                    let boxX: CGFloat = candidate.width == width ? 0.12 : 0.02
                    let boxW: CGFloat = candidate.width == width ? 0.46 : 0.96
                    return [
                        KMOCRLineObservation(
                            text: "TEL 06-1234-5678",
                            confidence: 0.96,
                            boundingBox: CGRect(x: boxX, y: 0.15, width: boxW, height: 0.70)
                        ),
                    ]
                },
                detectBarcodes: { candidateImage, allowTiled in
                    try await KMVisionRedactor.detectBarcodes(
                        on: candidateImage,
                        allowTiledFallback: allowTiled
                    ) { _ in
                        let idx = barcodeCallCounter.withLock { value -> Int in
                            value += 1
                            return value
                        }
                        if allowTiled && idx == 3 + barcodeTileIdx + 1 {
                            return [(rect: barcodeLocal, symbology: .code128)]
                        }
                        return []
                    }
                }
            )
        }

        #expect(outcome.diagnostics.acceptedPass == 1)
        #expect(outcome.diagnostics.stopReason == nil)
        #expect(outcome.diagnostics.maskRules.contains { $0.contains(.barcode) })
        #expect(outcome.diagnostics.maskRules.contains { $0.contains(.digitsLeadingZero10To11) })

        let result = try #require(outcome.result)
        let source = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(KMVisionRedactor.verifyPixelGate(rendered, masks: result.masks))
        #expect(try Self.darkFraction(rendered, region: barcodePx) >= 0.95)
        #expect(try Self.darkFraction(rendered, region: phoneBandPx) >= 0.95)
    }

    // MARK: - Helpers

    private final class LockedBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value

        init(_ initial: Value) {
            self.stored = initial
        }

        func get() -> Value {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        @discardableResult
        func withLock<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&stored)
        }
    }

    private static func makeSyntheticImage(width: Int, height: Int, draw: (CGContext) -> Void) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return try #require(context.makeImage())
    }

    private static func makeSyntheticJPEG(width: Int, height: Int, draw: (CGContext) -> Void) throws -> Data {
        let image = try makeSyntheticImage(width: width, height: height, draw: draw)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        )
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Draws segmented glyph-like dark ink blocks inside `rect` (bottom-left pixel coordinates)
    /// so row ink density mimics printed text (~35–45% across the line) rather than a solid black bar.
    private static func drawTextLikeInkLine(in context: CGContext, rect: CGRect) {
        context.setFillColor(gray: 0.08, alpha: 1)
        let glyphWidth: CGFloat = 12
        let strideStep: CGFloat = 22
        var x = rect.minX
        while x + glyphWidth <= rect.maxX {
            context.fill(CGRect(x: x, y: rect.minY, width: glyphWidth, height: rect.height))
            x += strideStep
        }
    }

    private static func pixelRectToVisionNormalized(_ rect: CGRect, imageWidth: Int, imageHeight: Int) -> CGRect {
        CGRect(
            x: rect.minX / CGFloat(imageWidth),
            y: rect.minY / CGFloat(imageHeight),
            width: rect.width / CGFloat(imageWidth),
            height: rect.height / CGFloat(imageHeight)
        )
    }

    private static func topLeftPixelRectToVisionNormalized(_ rect: CGRect, imageWidth: Int, imageHeight: Int) -> CGRect {
        let w = CGFloat(imageWidth)
        let h = CGFloat(imageHeight)
        return CGRect(
            x: rect.minX / w,
            y: (h - rect.maxY) / h,
            width: rect.width / w,
            height: rect.height / h
        )
    }

    private static func visionNormalizedToCropNormalized(
        _ fullNorm: CGRect,
        cropRect: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect {
        let w = CGFloat(imageWidth)
        let h = CGFloat(imageHeight)
        let fullTopLeftMinX = fullNorm.minX * w
        let fullTopLeftMaxX = fullNorm.maxX * w
        let fullTopLeftMinY = h * (1 - fullNorm.maxY)
        let fullTopLeftMaxY = h * (1 - fullNorm.minY)

        let localMinX = (fullTopLeftMinX - cropRect.minX) / cropRect.width
        let localMaxX = (fullTopLeftMaxX - cropRect.minX) / cropRect.width
        let localMinY = 1 - (fullTopLeftMaxY - cropRect.minY) / cropRect.height
        let localMaxY = 1 - (fullTopLeftMinY - cropRect.minY) / cropRect.height
        return CGRect(x: localMinX, y: localMinY, width: localMaxX - localMinX, height: localMaxY - localMinY)
    }

    private static func uniqueSortedEdges(_ values: [CGFloat], epsilon: CGFloat = 1e-4) -> [CGFloat] {
        var result: [CGFloat] = []
        for value in values.sorted() {
            if let last = result.last, abs(value - last) <= epsilon {
                continue
            }
            result.append(value)
        }
        return result
    }

    private static func expectRectApproximatelyEqual(
        _ actual: CGRect,
        _ expected: CGRect,
        tolerance: CGFloat,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(abs(actual.minX - expected.minX) <= tolerance, "minX \(actual.minX) != \(expected.minX)", sourceLocation: sourceLocation)
        #expect(abs(actual.minY - expected.minY) <= tolerance, "minY \(actual.minY) != \(expected.minY)", sourceLocation: sourceLocation)
        #expect(abs(actual.width - expected.width) <= tolerance, "width \(actual.width) != \(expected.width)", sourceLocation: sourceLocation)
        #expect(abs(actual.height - expected.height) <= tolerance, "height \(actual.height) != \(expected.height)", sourceLocation: sourceLocation)
    }

    private static func darkFraction(_ image: CGImage, region: CGRect) throws -> Double {
        let slice = try #require(image.cropping(to: CGRect(
            x: region.minX,
            y: CGFloat(image.height) - region.maxY,
            width: region.width,
            height: region.height
        )))
        let count = slice.width * slice.height
        var pixels = [UInt8](repeating: 0, count: count)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress,
                width: slice.width,
                height: slice.height,
                bitsPerComponent: 8,
                bytesPerRow: slice.width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(slice, in: CGRect(x: 0, y: 0, width: slice.width, height: slice.height))
        }
        return Double(pixels.filter { $0 < 24 }.count) / Double(count)
    }
}
