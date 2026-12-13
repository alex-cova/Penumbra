import AppKit
import CoreText
import Metal
import XCTest
@testable import Penumbra

@MainActor
final class MetalDecorationTests: XCTestCase {
    private let font = CTFontCreateWithName("Menlo" as CFString, 13, nil)
    private var nextRevision: UInt64 = 1

    func testInstancePageOrderIsDeterministic() {
        XCTAssertEqual(
            MetalRenderer.deterministicPageOrder([7, 2, 11, 2]),
            [2, 2, 7, 11]
        )
    }

    private func encodeFrame(_ renderer: MetalRenderer, capture: Bool = false, held: MTLCommandBuffer? = nil) throws -> Bool {
        let device = try XCTUnwrap(MetalContext.shared.device)
        let command = try XCTUnwrap(held ?? MetalContext.shared.commandQueue?.makeCommandBuffer())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 512, height: 128, mipmapped: false
        )
        descriptor.usage = .renderTarget
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        let size = CGSize(width: 512, height: 128)
        let applied = capture
            ? renderer.encodeForCapture(into: encoder, commandBuffer: command, drawableSize: size)
            : renderer.encode(into: encoder, commandBuffer: command, drawableSize: size)
        encoder.endEncoding()
        if applied, held == nil {
            command.commit()
            command.waitUntilCompleted()
            XCTAssertNil(command.error)
        }
        return applied
    }

    func testPageOrderAndRetirementAcrossIncrementalAndFullRebuilds() throws {
        let atlas = try makeAtlas()
        let frame = CGRect(x: 0, y: 0, width: 256, height: 64)
        let canvas = MetalTextCanvasView(frame: frame)
        let renderer = try XCTUnwrap(MetalRenderer(canvasView: canvas, atlas: atlas))
        renderer.setViewport(frame, canvasFrame: frame, scale: 2)
        var first = makeSpec(line: makeLine("a"), frame: CGRect(x: 2, y: 0, width: 100, height: 18))
        first.id = LineFragmentID(lineId: "z", lineFragmentIndex: 0)
        var second = first
        second.id = LineFragmentID(lineId: "a", lineFragmentIndex: 0)
        second.frame.origin.y = 4
        renderer.upsertFragment(second)
        renderer.upsertFragment(first)
        XCTAssertTrue(try encodeFrame(renderer))
        let incremental = renderer.debugUploadedTextGlyphs()
        XCTAssertEqual(incremental.count, 2)
        XCTAssertLessThan(try XCTUnwrap(incremental.first).origin.y, try XCTUnwrap(incremental.last).origin.y)
        XCTAssertEqual(renderer.debugStats.overlayBucketCount, 0)
        XCTAssertTrue(try encodeFrame(renderer, capture: true))
        XCTAssertEqual(renderer.debugUploadedTextGlyphs(), incremental)
        let held = try XCTUnwrap(MetalContext.shared.commandQueue?.makeCommandBuffer())
        XCTAssertTrue(try encodeFrame(renderer, held: held))
        renderer.removeFragments(ids: [first.id, second.id])
        XCTAssertTrue(try encodeFrame(renderer))
        XCTAssertEqual(renderer.debugStats.textBucketCount, 0)
        XCTAssertEqual(renderer.debugStats.allocatedInstanceBytes, 0)
        held.commit()
        held.waitUntilCompleted()
        XCTAssertNil(held.error)
        renderer.upsertFragment(first)
        XCTAssertTrue(try encodeFrame(renderer))
        XCTAssertEqual(renderer.debugUploadedTextGlyphs(), Array(incremental.prefix(1)))
    }

    func testDecorationChangesAndAllocationRetry() throws {
        let atlas = try makeAtlas()
        let frame = CGRect(x: 0, y: 0, width: 256, height: 64)
        let canvas = MetalTextCanvasView(frame: frame)
        var fail = true
        let renderer = try XCTUnwrap(MetalRenderer(canvasView: canvas, atlas: atlas, allocate: { device, size in
            fail ? nil : makeSharedInstanceBuffer(device: device, length: size)
        }))
        renderer.setViewport(frame, canvasFrame: frame, scale: 2)
        var spec = makeSpec(line: makeLine("hello"), frame: CGRect(x: 0, y: 0, width: 100, height: 18))
        renderer.upsertFragment(spec)
        XCTAssertFalse(try encodeFrame(renderer))
        fail = false
        XCTAssertTrue(try encodeFrame(renderer))
        let before = renderer.debugStats
        XCTAssertGreaterThan(before.glyphUploadBytes, 0)
        spec.decorations.markedRange = NSRange(location: 0, length: 3)
        renderer.upsertFragment(spec)
        fail = true
        XCTAssertFalse(try encodeFrame(renderer))
        fail = false
        XCTAssertTrue(try encodeFrame(renderer))
        XCTAssertEqual(renderer.debugStats.bufferAllocationFailureCount, 2)
        XCTAssertGreaterThan(renderer.debugStats.solidInstanceCount, 0)
        spec.decorations.highlighted = [HighlightedRangeFragment(
            range: NSRange(location: 0, length: 4), containsStart: true, containsEnd: true,
            color: .red, cornerRadius: 0, style: .squiggle(color: .red)
        )]
        renderer.upsertFragment(spec)
        XCTAssertTrue(try encodeFrame(renderer))
        XCTAssertEqual(renderer.debugStats.glyphPageWriteCount, before.glyphPageWriteCount)
        XCTAssertEqual(renderer.debugStats.glyphUploadBytes, before.glyphUploadBytes)
        spec.decorations.foldPlaceholder = "..."
        renderer.upsertFragment(spec)
        XCTAssertTrue(try encodeFrame(renderer))
        XCTAssertEqual(renderer.debugStats.overlayBucketCount, 1)
        XCTAssertEqual(renderer.debugStats.glyphPageWriteCount, before.glyphPageWriteCount + 1)
        spec.decorations.foldPlaceholder = nil
        renderer.upsertFragment(spec)
        XCTAssertTrue(try encodeFrame(renderer))
        XCTAssertEqual(renderer.debugStats.overlayBucketCount, 0)
        XCTAssertEqual(renderer.debugStats.glyphPageWriteCount, before.glyphPageWriteCount + 1)
    }

    func testFailedOverflowPreservesSlotUntilRetry() throws {
        guard let device = MetalContext.shared.device else { throw XCTSkip("Metal is not available") }
        var fail = false
        let buffer = try XCTUnwrap(GlyphInstanceBuffer(device: device, allocate: { device, size in
            fail ? nil : makeSharedInstanceBuffer(device: device, length: size)
        }))
        let glyph = GlyphInstance(origin: .zero, size: .zero, uvOrigin: .zero, uvSize: .zero, color: .zero, atlasPage: 1)
        XCTAssertTrue(buffer.write([glyph]))
        let large = Array(repeating: glyph, count: GlyphInstanceBuffer.maximumCapacity + 1)
        fail = true
        XCTAssertFalse(buffer.write(large))
        XCTAssertEqual(buffer.instances, [glyph])
        XCTAssertEqual(buffer.count, 1)
        fail = false
        XCTAssertTrue(buffer.write(large))
        XCTAssertEqual(buffer.count, large.count)
        XCTAssertEqual(buffer.overflowBuffers.count, 1)
    }

    // MARK: - Highlights

    func testStandardHighlightSpansCTLineOffsets() throws {
        let atlas = try makeAtlas()
        let line = makeLine("hello world")
        let highlight = HighlightedRangeFragment(
            range: NSRange(location: 2, length: 3),
            containsStart: true,
            containsEnd: true,
            color: .systemYellow,
            cornerRadius: 4,
            style: .standard
        )
        let spec = makeSpec(line: line, frame: CGRect(x: 100, y: 40, width: 320, height: 18), highlighted: [highlight])
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 2, budget: &budget)

        XCTAssertEqual(geometry.underlaySolids.count, 1)
        let solid = try XCTUnwrap(geometry.underlaySolids.first)
        let expectedStart = 100 + CTLineGetOffsetForStringIndex(line, 2, nil)
        let expectedEnd = 100 + CTLineGetOffsetForStringIndex(line, 5, nil)
        XCTAssertEqual(Double(solid.origin.x), Double(expectedStart), accuracy: 0.01)
        XCTAssertEqual(Double(solid.origin.y), 40, accuracy: 0.01)
        XCTAssertEqual(Double(solid.size.x), Double(expectedEnd - expectedStart), accuracy: 0.01)
        XCTAssertEqual(Double(solid.size.y), 18, accuracy: 0.01)
        XCTAssertEqual(solid.roundedCornersMask, SolidInstance.allCornersMask)
        XCTAssertGreaterThan(solid.fillColor.w, 0)
        XCTAssertEqual(solid.strokeWidth, 0)
    }

    func testStandardHighlightExtendsToCanvasEdgeAtLineEnd() throws {
        let atlas = try makeAtlas()
        let line = makeLine("abc")
        let highlight = HighlightedRangeFragment(
            range: NSRange(location: 1, length: 2),
            containsStart: false,
            containsEnd: true,
            color: .systemYellow,
            cornerRadius: 4,
            style: .standard
        )
        var decorations = decorations(highlighted: [highlight])
        decorations.fragmentRangeUpperBound = 3
        decorations.endsWithLineBreak = true
        let spec = makeSpec(line: line, frame: CGRect(x: 0, y: 0, width: 500, height: 18), decorations: decorations)
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 1, budget: &budget)

        let solid = try XCTUnwrap(geometry.underlaySolids.first)
        let start = CTLineGetOffsetForStringIndex(line, 1, nil)
        XCTAssertEqual(Double(solid.origin.x + solid.size.x), 500, accuracy: 0.01, "highlight should reach the canvas edge")
        XCTAssertEqual(Double(solid.origin.x), Double(start), accuracy: 0.01)
    }

    func testUnderlineHighlightSitsAtBottomAcrossOffsets() throws {
        let atlas = try makeAtlas()
        let line = makeLine("underline me")
        let highlight = HighlightedRangeFragment(
            range: NSRange(location: 0, length: 9),
            containsStart: true,
            containsEnd: true,
            color: .systemBlue,
            cornerRadius: 0,
            style: .underline(color: .systemBlue)
        )
        let spec = makeSpec(line: line, frame: CGRect(x: 10, y: 0, width: 300, height: 20), highlighted: [highlight])
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 1, budget: &budget)

        let solid = try XCTUnwrap(geometry.underlaySolids.first)
        let start = 10 + CTLineGetOffsetForStringIndex(line, 0, nil)
        let end = 10 + CTLineGetOffsetForStringIndex(line, 9, nil)
        XCTAssertEqual(Double(solid.origin.x), Double(start), accuracy: 0.01)
        XCTAssertEqual(Double(solid.size.x), Double(end - start), accuracy: 0.01)
        XCTAssertEqual(Double(solid.size.y), Double(MetalDecorationBuilder.squiggleLineWidth), accuracy: 0.01)
        // Bottom-aligned: within a couple of points of the fragment's bottom edge.
        XCTAssertLessThan(abs(Double(solid.origin.y + solid.size.y) - 18), 2.0)
    }

    func testSquiggleHighlightEmitsRibbonWithinRange() throws {
        let atlas = try makeAtlas()
        let line = makeLine("squiggle")
        let highlight = HighlightedRangeFragment(
            range: NSRange(location: 0, length: 8),
            containsStart: true,
            containsEnd: true,
            color: .systemRed,
            cornerRadius: 0,
            style: .squiggle(color: .systemRed)
        )
        let spec = makeSpec(line: line, frame: CGRect(x: 5, y: 0, width: 200, height: 18), highlighted: [highlight])
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 1, budget: &budget)

        XCTAssertTrue(geometry.underlaySolids.isEmpty, "squiggles are triangles, not solids")
        XCTAssertFalse(geometry.underlayTriangles.isEmpty)
        XCTAssertEqual(geometry.underlayTriangles.count % 3, 0, "triangle list")
        let startX = 5 + CTLineGetOffsetForStringIndex(line, 0, nil)
        let endX = 5 + CTLineGetOffsetForStringIndex(line, 8, nil)
        let xs = geometry.underlayTriangles.map { CGFloat($0.position.x) }
        XCTAssertGreaterThanOrEqual(xs.min() ?? 0, startX - 1)
        XCTAssertLessThanOrEqual(xs.max() ?? 0, endX + 1)
    }

    func testOutlineHighlightProducesStrokeAndOptionalFill() throws {
        let atlas = try makeAtlas()
        let line = makeLine("outline")
        func geometry(fill: Bool) -> SolidInstance {
            let highlight = HighlightedRangeFragment(
                range: NSRange(location: 0, length: 7),
                containsStart: true,
                containsEnd: true,
                color: .systemGreen,
                cornerRadius: 2.5,
                style: .outline(color: .systemGreen, fill: fill)
            )
            let spec = makeSpec(line: line, frame: CGRect(x: 0, y: 0, width: 200, height: 18), highlighted: [highlight])
            var budget = GlyphRasterBudget()
            return MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 1, budget: &budget).underlaySolids[0]
        }
        let filled = geometry(fill: true)
        let stroked = geometry(fill: false)
        XCTAssertEqual(filled.strokeWidth, 0.5)
        XCTAssertGreaterThan(filled.strokeColor.w, 0)
        XCTAssertGreaterThan(filled.fillColor.w, 0)
        XCTAssertEqual(stroked.fillColor.w, 0, "no fill when fill: false")
        XCTAssertGreaterThan(stroked.strokeColor.w, 0)
    }

    // MARK: - Marked text

    func testMarkedRangeFillMatchesOffsets() throws {
        let atlas = try makeAtlas()
        let line = makeLine("marked text")
        var decorations = decorations()
        decorations.markedRange = NSRange(location: 0, length: 6)
        decorations.markedColor = .systemPurple
        decorations.markedRadius = 3
        let spec = makeSpec(line: line, frame: CGRect(x: 12, y: 4, width: 200, height: 18), decorations: decorations)
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 1, budget: &budget)

        let solid = try XCTUnwrap(geometry.underlaySolids.first)
        let start = 12 + CTLineGetOffsetForStringIndex(line, 0, nil)
        let end = 12 + CTLineGetOffsetForStringIndex(line, 6, nil)
        XCTAssertEqual(Double(solid.origin.x), Double(start), accuracy: 0.01)
        XCTAssertEqual(Double(solid.size.x), Double(end - start), accuracy: 0.01)
        XCTAssertEqual(solid.cornerRadius, 3)
    }

    // MARK: - Fold placeholder

    func testFoldPlaceholderChipUsesVariableWidthText() throws {
        let atlas = try makeAtlas()
        let line = makeLine("collapsed")
        var decorations = decorations()
        decorations.foldPlaceholder = "{...}"
        let spec = makeSpec(
            line: line,
            frame: CGRect(x: 0, y: 0, width: 400, height: 60),
            decorations: decorations
        )
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 2, budget: &budget)
        let endOfLineX = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let chip = try XCTUnwrap(geometry.overlaySolids.first)
        XCTAssertGreaterThan(Double(chip.size.x), 20, "block placeholder should be wider than a single glyph")
        XCTAssertGreaterThanOrEqual(Double(chip.origin.x), Double(endOfLineX))
    }

    /// A chip at the line's first character sits left of the text frame: Metal puts
    /// its pill at the frame's left edge minus the chip's width.
    func testLineStartChipSitsLeftOfTheTextFrameInBothRenderers() throws {
        let atlas = try makeAtlas()
        let line = makeLine("call(1, 2);")
        let appearance = InlayHintAppearance.standard
        let width = appearance.width(of: "n:")
        var decorations = decorations()
        decorations.inlayHints = [LineInlayHint(localOffset: 0, label: "n:", kind: .parameter, width: width, appearance: appearance)]
        let frame = CGRect(x: 100, y: 0, width: 300, height: 20)
        var spec = makeSpec(line: line, frame: frame, decorations: decorations)
        spec.leadingInset = width
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 2, budget: &budget)
        let pill = try XCTUnwrap(geometry.overlaySolids.first)
        XCTAssertEqual(CGFloat(pill.origin.x), frame.minX - width, accuracy: 0.01)
    }

    /// The underline under a hovered linked part is one extra 1 pt solid under exactly that part of the label,
    /// at the x the Core Graphics renderer uses (both read ``LineInlayHint/underlineSpan(for:)``).
    func testHoveredLinkedPartIsUnderlinedUnderExactlyThatPartOfTheLabel() throws {
        let atlas = try makeAtlas()
        let line = makeLine("call(1, 2);")
        let appearance = InlayHintAppearance.standard
        let label = ": List<String>"
        let width = appearance.width(of: label)
        func build(underline: NSRange?) -> MetalDecorationGeometry {
            var decorations = decorations()
            var hint = LineInlayHint(localOffset: 5, label: label, kind: .type, width: width, appearance: appearance)
            hint.underlinedLabelRange = underline
            decorations.inlayHints = [hint]
            let spec = makeSpec(line: line, frame: CGRect(x: 0, y: 0, width: 300, height: 20), decorations: decorations)
            var budget = GlyphRasterBudget()
            return MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 2, budget: &budget)
        }
        let plain = build(underline: nil)
        XCTAssertEqual(plain.overlaySolids.count, 1, "only the pill without a hover")
        let range = NSRange(location: 2, length: 4)
        let hovered = build(underline: range)
        XCTAssertEqual(hovered.overlaySolids.count, 2)
        let pill = hovered.overlaySolids[0]
        let rule = hovered.overlaySolids[1]
        let span = try XCTUnwrap(LineInlayHint(localOffset: 5, label: label, kind: .type, width: width, appearance: appearance).underlineSpan(for: range))
        XCTAssertEqual(CGFloat(rule.origin.x), CGFloat(pill.origin.x) + InlayHintAppearance.horizontalPadding + span.start, accuracy: 0.01)
        XCTAssertEqual(CGFloat(rule.size.x), span.width, accuracy: 0.01)
        XCTAssertEqual(rule.size.y, 1)
        XCTAssertEqual(CGFloat(rule.origin.y), CGFloat(pill.origin.y + pill.size.y) - 3, accuracy: 0.01, "inside the pill, near its bottom")
        XCTAssertLessThan(CGFloat(rule.origin.x + rule.size.x), CGFloat(pill.origin.x + pill.size.x), "within the pill")
        XCTAssertGreaterThan(span.start, 0, "the colon is not underlined")
    }

    func testFoldPlaceholderChipUsesSystem11MediumNotThemeFont() throws {
        let atlas = try makeAtlas()
        let line = makeLine("collapsed")
        var decorations = decorations()
        decorations.foldPlaceholder = "\u{22EF}"
        let bigFont = CTFontCreateWithName("Menlo" as CFString, 48, nil)
        let spec = makeSpec(
            line: line,
            frame: CGRect(x: 0, y: 0, width: 400, height: 60),
            decorations: decorations,
            fallbackFont: bigFont
        )
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 2, budget: &budget)

        XCTAssertFalse(geometry.overlaySolids.isEmpty, "fold chip background")
        XCTAssertFalse(geometry.overlayGlyphs.isEmpty, "fold placeholder text")
        // The glyph must be sized from the 11 pt medium system font, not the 48 pt theme font.
        let tallestGlyph = geometry.overlayGlyphs.map { CGFloat($0.size.y) }.max() ?? 0
        XCTAssertLessThan(tallestGlyph, 24, "fold text should be ~11 pt, not 48 pt")
        // Chip starts after the typeset content.
        let endOfLineX = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let chip = try XCTUnwrap(geometry.overlaySolids.first)
        XCTAssertGreaterThanOrEqual(Double(chip.origin.x), Double(endOfLineX))
    }

    // MARK: - Invisible characters

    func testInvisibleTabSymbolEmittedForResolvedLayout() throws {
        let atlas = try makeAtlas()
        let string = "a\tb"
        let line = makeLine(string)
        let configuration = InvisibleCharacterConfiguration()
        configuration.showTabs = true
        configuration.font = NSFont.systemFont(ofSize: 12)
        let fragment = LineFragment(
            id: LineFragmentID(lineId: "l", lineFragmentIndex: 0),
            index: 0,
            visibleRange: NSRange(location: 0, length: (string as NSString).length),
            line: line,
            descent: 3,
            baseSize: CGSize(width: 40, height: 16),
            scaledSize: CGSize(width: 40, height: 18),
            yPosition: 0
        )
        let layout = InvisibleCharacterLayout.resolve(fragmentString: string, lineFragment: fragment, configuration: configuration)
        XCTAssertEqual(layout.symbols.count, 1)
        let mark = try XCTUnwrap(layout.symbols.first)
        XCTAssertEqual(mark.string, configuration.tabSymbol)
        XCTAssertEqual(Double(mark.x), Double(CTLineGetOffsetForStringIndex(line, 1, nil)), accuracy: 0.01)

        var decorations = decorations()
        decorations.invisibles = layout
        let spec = makeSpec(line: line, frame: CGRect(x: 0, y: 0, width: 200, height: 18), decorations: decorations)
        var budget = GlyphRasterBudget()
        let geometry = MetalDecorationBuilder.build(spec: spec, atlas: atlas, scale: 2, budget: &budget)
        XCTAssertFalse(geometry.symbolGlyphs.isEmpty, "the tab symbol should rasterize into the atlas")
    }

    func testInvisibleLayoutIsEmptyWhenFeatureOff() {
        let line = makeLine("plain text")
        let configuration = InvisibleCharacterConfiguration()
        let fragment = LineFragment(
            id: LineFragmentID(lineId: "l", lineFragmentIndex: 0),
            index: 0,
            visibleRange: NSRange(location: 0, length: 10),
            line: line,
            descent: 3,
            baseSize: CGSize(width: 60, height: 16),
            scaledSize: CGSize(width: 60, height: 18),
            yPosition: 0
        )
        let layout = InvisibleCharacterLayout.resolve(fragmentString: "plain text", lineFragment: fragment, configuration: configuration)
        XCTAssertTrue(layout.isEmpty)
    }
}

private extension MetalDecorationTests {
    func makeLine(_ string: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
    }

    func decorations(highlighted: [HighlightedRangeFragment] = []) -> LineFragmentDecorations {
        LineFragmentDecorations(
            highlighted: highlighted,
            markedRange: nil,
            markedColor: .windowBackgroundColor,
            markedRadius: 0,
            unfocusedAlpha: 1,
            focusedRanges: [],
            foldPlaceholder: nil
        )
    }

    func makeSpec(
        line: CTLine,
        frame: CGRect,
        highlighted: [HighlightedRangeFragment] = [],
        decorations: LineFragmentDecorations? = nil,
        fallbackFont: CTFont? = nil
    ) -> LineFragmentPaintSpec {
        defer { nextRevision += 1 }
        return LineFragmentPaintSpec(
            id: LineFragmentID(lineId: "line", lineFragmentIndex: 0),
            lineID: DocumentLineNodeID(value: 1),
            frame: frame,
            line: line,
            descent: 3,
            baseSize: CGSize(width: frame.width, height: frame.height - 2),
            scaledSize: CGSize(width: frame.width, height: frame.height),
            decorations: decorations ?? self.decorations(highlighted: highlighted),
            fallbackFont: fallbackFont ?? font,
            fallbackColor: .labelColor,
            appearance: nil,
            lineRevision: nextRevision
        )
    }

    func makeAtlas() throws -> GlyphAtlas {
        guard MetalContext.isAvailable,
              let device = MetalContext.shared.device,
              let queue = MetalContext.shared.commandQueue else {
            throw XCTSkip("Metal is not available")
        }
        return GlyphAtlas(device: device, commandQueue: queue, hasUnifiedMemory: device.hasUnifiedMemory)
    }
}
