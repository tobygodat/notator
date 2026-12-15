import CNotatorCore
import Foundation
import Metal
import os
import simd

/// Uniforms shared by the ink, pencil, highlighter, and scribble-wash passes.
struct InkPassUniforms {
    var viewProj: simd_float4x4
    var paperSize: SIMD2<Float>
    var zoomScale: Float
    var opacityScale: Float
    var overrideColor: SIMD4<Float>    // If overrideColor.a > 0, tints vertices (e.g. terracotta Scribble wash)
    var paperIsDark: UInt32
    var _pad0: UInt32 = 0
    var _pad1: SIMD2<Float> = .zero
}

/// Uniforms for procedural vector paper template rendering (zero-texture crispness at any zoom).
struct PaperUniforms {
    var fillColor: SIMD4<Float>
    var ruleColor: SIMD4<Float>
    var marginColor: SIMD4<Float>
    var tileOriginPage: SIMD2<Float>
    var tileSizePage: SIMD2<Float>
    var pageSize: SIMD2<Float>
    var spacing: Float
    var templateKind: UInt32
    var pixelsPerPoint: Float
    var paperIsDark: UInt32

    init(page: PageSummary, rect: CGRect, pixelsPerPoint: Float) {
        fillColor = page.paperSurface.fillRGBA
        ruleColor = page.paperSurface.ruleRGBA
        marginColor = page.paperSurface.marginRGBA
        tileOriginPage = SIMD2(Float(rect.minX), Float(rect.minY))
        tileSizePage = SIMD2(Float(rect.width), Float(rect.height))
        pageSize = SIMD2(page.canvasWidthPoints, page.heightPoints)
        spacing = page.template.spacingPoints
        templateKind = UInt32(page.template.rawValue)
        self.pixelsPerPoint = pixelsPerPoint
        paperIsDark = page.paperSurface.isDark ? 1 : 0
    }
}

/// Uniforms for tile compositing blit.
struct TileBlitUniforms {
    var clipOrigin: SIMD2<Float>
    var clipSize: SIMD2<Float>
    var alpha: Float
    var _pad0: Float = 0
    var _pad1: SIMD2<Float> = .zero
}

/// Uniforms for lasso dashed outline / selection bounding box overlay.
struct LassoUniforms {
    var viewProj: simd_float4x4
    var color: SIMD4<Float>
    var phase: Float
    var dashFreq: Float = 0.9
    var _pad1: SIMD2<Float> = .zero
}

/// Uniforms for 120Hz Lasso transform corner scale & rotation handles.
struct LassoHandleUniforms {
    var viewportSize: SIMD2<Float>
    var centerScreen: SIMD2<Float>
    var radiusScreen: Float
    var isRotationKnob: UInt32
    var _pad: SIMD2<Float> = .zero
    var fillColor: SIMD4<Float>
    var ringColor: SIMD4<Float>
}

/// Uniforms for 120Hz translucent architectural straightedge / ruler overlay.
struct RulerUniforms {
    var viewportSize: SIMD2<Float>
    var centerScreen: SIMD2<Float>
    var sizeScreen: SIMD2<Float>
    var angleRad: Float
    var pixelsPerPoint: Float
    var isDark: UInt32
    var isSnapped: UInt32
    var _pad: SIMD2<Float> = .zero
    var fillColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var tickColor: SIMD4<Float>
    var accentColor: SIMD4<Float>
}

/// Uniforms for 120Hz Apple Pencil hover cursor / tilted nib / chisel / graphite shadow.
/// 96-byte 16-byte-aligned layout mirrored identically in MSL `HoverCursorUniforms`.
struct HoverCursorUniforms {
    var viewportSize: SIMD2<Float>
    var centerScreen: SIMD2<Float>
    var radiiScreen: SIMD2<Float>
    var shadowOffsetScreen: SIMD2<Float>
    var rotationRad: Float
    var cursorKind: UInt32 // 0=round, 1=calligraphy, 2=pencil, 3=chisel, 4=eraser
    var zOffset: Float
    var paperIsDark: UInt32
    var ringColor: SIMD4<Float>
    var fillColor: SIMD4<Float>
    var contrastRingColor: SIMD4<Float>
}

/// Uniforms for tactile GPU paper sheet drop shadow + crisp 1px edge hairline on the desk.
struct PaperShadowUniforms {
    var viewportSize: SIMD2<Float>
    var pageOriginScreen: SIMD2<Float>
    var pageSizeScreen: SIMD2<Float>
    var shadowColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var shadowRadius: Float
    var shadowOffsetY: Float
    var cornerRadius: Float
    var borderWidth: Float
}

/// Runtime-compiled Metal shader pipelines with `MTLBinaryArchive` disk caching.
/// Uses the exact 40-byte `NotatorInkVertex` stride from `notator_core.h` for zero-copy streaming.
@MainActor
final class InkShaderLibrary {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "MetalShaders")

    let device: MTLDevice
    let paperPipeline: MTLRenderPipelineState
    let pdfPaperPipeline: MTLRenderPipelineState
    let paperShadowPipeline: MTLRenderPipelineState
    let inkPipeline: MTLRenderPipelineState
    let highlighterAccumPipeline: MTLRenderPipelineState
    let paperRevealPipeline: MTLRenderPipelineState
    let tileBlitPipeline: MTLRenderPipelineState
    let opaqueTileBlitPipeline: MTLRenderPipelineState
    let premulBlitPipeline: MTLRenderPipelineState
    let screenHighlighterPipeline: MTLRenderPipelineState
    let pdfHighlighterBlitPipeline: MTLRenderPipelineState
    let lassoLinePipeline: MTLRenderPipelineState
    let lassoHandlePipeline: MTLRenderPipelineState
    let hoverCursorPipeline: MTLRenderPipelineState
    let rulerPipeline: MTLRenderPipelineState
    let tileSampler: MTLSamplerState
    let pdfTileSampler: MTLSamplerState

    init(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        self.device = device

        let options = MTLCompileOptions()
        if #available(iOS 18.0, macOS 15.0, *) {
            options.mathMode = .fast
        } else {
            options.fastMathEnabled = true
        }
        let library = try device.makeLibrary(source: Self.mslSource, options: options)

        #if os(iOS) && !targetEnvironment(simulator)
        let archiveURL = Self.binaryArchiveCacheURL()
        let archive = Self.openOrCreateBinaryArchive(device: device, url: archiveURL)
        let archives: [MTLBinaryArchive] = archive.map { [$0] } ?? []
        #else
        // MTLSimDriver has no target architecture and calls abort() inside MTLBinaryArchive.serialize(to:).
        let archives: [MTLBinaryArchive] = []
        #endif

        let inkVertexDescriptor = Self.makeNotatorInkVertexDescriptor()

        // 1. Procedural Paper Template pipeline
        let paperDesc = MTLRenderPipelineDescriptor()
        paperDesc.label = "Notator.PaperTemplate"
        paperDesc.vertexFunction = library.makeFunction(name: "fullscreen_quad_vert")
        paperDesc.fragmentFunction = library.makeFunction(name: "paper_template_frag")
        paperDesc.colorAttachments[0].pixelFormat = pixelFormat
        paperDesc.binaryArchives = archives
        self.paperPipeline = try device.makeRenderPipelineState(descriptor: paperDesc)

        let pdfPaperDesc = MTLRenderPipelineDescriptor()
        pdfPaperDesc.label = "Notator.PDFPaper"
        pdfPaperDesc.vertexFunction = library.makeFunction(name: "tile_blit_vert")
        pdfPaperDesc.fragmentFunction = library.makeFunction(name: "pdf_paper_frag")
        pdfPaperDesc.colorAttachments[0].pixelFormat = pixelFormat
        pdfPaperDesc.binaryArchives = archives
        self.pdfPaperPipeline = try device.makeRenderPipelineState(descriptor: pdfPaperDesc)

        // 1b. Tactile Paper Sheet Drop Shadow & 1px Hairline Border pipeline
        let shadowDesc = MTLRenderPipelineDescriptor()
        shadowDesc.label = "Notator.PaperShadow"
        shadowDesc.vertexFunction = library.makeFunction(name: "paper_shadow_vert")
        shadowDesc.fragmentFunction = library.makeFunction(name: "paper_shadow_frag")
        shadowDesc.colorAttachments[0].pixelFormat = pixelFormat
        shadowDesc.colorAttachments[0].isBlendingEnabled = true
        shadowDesc.colorAttachments[0].rgbBlendOperation = .add
        shadowDesc.colorAttachments[0].alphaBlendOperation = .add
        shadowDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        shadowDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        shadowDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        shadowDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        shadowDesc.binaryArchives = archives
        self.paperShadowPipeline = try device.makeRenderPipelineState(descriptor: shadowDesc)

        // 2. Analytic SDF Ink + Graphite Pencil + Scribble Wash pipeline
        let inkDesc = MTLRenderPipelineDescriptor()
        inkDesc.label = "Notator.InkSDF"
        inkDesc.vertexFunction = library.makeFunction(name: "ink_stroke_vert")
        inkDesc.fragmentFunction = library.makeFunction(name: "ink_stroke_frag")
        inkDesc.vertexDescriptor = inkVertexDescriptor
        inkDesc.colorAttachments[0].pixelFormat = pixelFormat
        inkDesc.colorAttachments[0].isBlendingEnabled = true
        inkDesc.colorAttachments[0].rgbBlendOperation = .add
        inkDesc.colorAttachments[0].alphaBlendOperation = .add
        inkDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        inkDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        inkDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        inkDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        inkDesc.binaryArchives = archives
        self.inkPipeline = try device.makeRenderPipelineState(descriptor: inkDesc)

        // 3. Live and tile highlighter accumulation pipeline (premultiplied max-blend into cleared scratch
        //     texture so overlapping highlighter passes never self-darken before compositing on paper)
        let hlAccumDesc = MTLRenderPipelineDescriptor()
        hlAccumDesc.label = "Notator.HighlighterAccum"
        hlAccumDesc.vertexFunction = library.makeFunction(name: "ink_stroke_vert")
        hlAccumDesc.fragmentFunction = library.makeFunction(name: "highlighter_accum_frag")
        hlAccumDesc.vertexDescriptor = inkVertexDescriptor
        hlAccumDesc.colorAttachments[0].pixelFormat = pixelFormat
        hlAccumDesc.colorAttachments[0].isBlendingEnabled = true
        hlAccumDesc.colorAttachments[0].rgbBlendOperation = .max
        hlAccumDesc.colorAttachments[0].alphaBlendOperation = .max
        hlAccumDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        hlAccumDesc.colorAttachments[0].destinationRGBBlendFactor = .one
        hlAccumDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        hlAccumDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
        hlAccumDesc.binaryArchives = archives
        self.highlighterAccumPipeline = try device.makeRenderPipelineState(descriptor: hlAccumDesc)

        // 4a. Tile Blit pipeline (straight alpha)
        let blitDesc = MTLRenderPipelineDescriptor()
        blitDesc.label = "Notator.TileBlit"
        blitDesc.vertexFunction = library.makeFunction(name: "tile_blit_vert")
        blitDesc.fragmentFunction = library.makeFunction(name: "tile_blit_frag")
        blitDesc.colorAttachments[0].pixelFormat = pixelFormat
        blitDesc.colorAttachments[0].isBlendingEnabled = true
        blitDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        blitDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        blitDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        blitDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        blitDesc.binaryArchives = archives
        self.tileBlitPipeline = try device.makeRenderPipelineState(descriptor: blitDesc)

        let revealDesc = MTLRenderPipelineDescriptor()
        revealDesc.colorAttachments[0] = blitDesc.colorAttachments[0]
        revealDesc.binaryArchives = archives
        revealDesc.label = "Notator.PaperReveal"
        revealDesc.vertexFunction = library.makeFunction(name: "fullscreen_quad_vert")
        revealDesc.fragmentFunction = library.makeFunction(name: "paper_reveal_frag")
        self.paperRevealPipeline = try device.makeRenderPipelineState(descriptor: revealDesc)

        // 4a-opaque. Opaque Tile Blit pipeline (non-blending copy for Layer 1 & PDF background underlay with .dontCare)
        let opaqueBlitDesc = MTLRenderPipelineDescriptor()
        opaqueBlitDesc.label = "Notator.OpaqueTileBlit"
        opaqueBlitDesc.vertexFunction = library.makeFunction(name: "tile_blit_vert")
        opaqueBlitDesc.fragmentFunction = library.makeFunction(name: "opaque_tile_blit_frag")
        opaqueBlitDesc.colorAttachments[0].pixelFormat = pixelFormat
        opaqueBlitDesc.colorAttachments[0].isBlendingEnabled = false
        opaqueBlitDesc.binaryArchives = archives
        self.opaqueTileBlitPipeline = try device.makeRenderPipelineState(descriptor: opaqueBlitDesc)

        // 4b. Premultiplied Blit pipeline (composites accumulated highlighter texture once onto paper)
        let premulBlitDesc = MTLRenderPipelineDescriptor()
        premulBlitDesc.label = "Notator.PremulBlit"
        premulBlitDesc.vertexFunction = library.makeFunction(name: "tile_blit_vert")
        premulBlitDesc.fragmentFunction = library.makeFunction(name: "tile_blit_frag")
        premulBlitDesc.colorAttachments[0].pixelFormat = pixelFormat
        premulBlitDesc.colorAttachments[0].isBlendingEnabled = true
        premulBlitDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        premulBlitDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        premulBlitDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        premulBlitDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        premulBlitDesc.binaryArchives = archives
        self.premulBlitPipeline = try device.makeRenderPipelineState(descriptor: premulBlitDesc)

        // Screen premultiplied highlights so white text on charcoal stays white.
        let screenDesc = MTLRenderPipelineDescriptor()
        screenDesc.label = "Notator.ScreenHighlighter"
        screenDesc.vertexFunction = library.makeFunction(name: "tile_blit_vert")
        screenDesc.fragmentFunction = library.makeFunction(name: "tile_blit_frag")
        screenDesc.colorAttachments[0].pixelFormat = pixelFormat
        screenDesc.colorAttachments[0].isBlendingEnabled = true
        screenDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        screenDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceColor
        screenDesc.colorAttachments[0].sourceAlphaBlendFactor = .zero
        screenDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
        screenDesc.binaryArchives = archives
        self.screenHighlighterPipeline = try device.makeRenderPipelineState(descriptor: screenDesc)

        // 4c. PDF Highlighter Multiply Blit pipeline (keeps black PDF text crisp underneath highlights)
        let pdfHlBlitDesc = MTLRenderPipelineDescriptor()
        pdfHlBlitDesc.label = "Notator.PDFHighlighterBlit"
        pdfHlBlitDesc.vertexFunction = library.makeFunction(name: "tile_blit_vert")
        pdfHlBlitDesc.fragmentFunction = library.makeFunction(name: "pdf_highlighter_blit_frag")
        pdfHlBlitDesc.colorAttachments[0].pixelFormat = pixelFormat
        pdfHlBlitDesc.colorAttachments[0].isBlendingEnabled = true
        pdfHlBlitDesc.colorAttachments[0].rgbBlendOperation = .add
        pdfHlBlitDesc.colorAttachments[0].alphaBlendOperation = .add
        pdfHlBlitDesc.colorAttachments[0].sourceRGBBlendFactor = .destinationColor
        pdfHlBlitDesc.colorAttachments[0].destinationRGBBlendFactor = .zero
        pdfHlBlitDesc.colorAttachments[0].sourceAlphaBlendFactor = .zero
        pdfHlBlitDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
        pdfHlBlitDesc.binaryArchives = archives
        self.pdfHighlighterBlitPipeline = try device.makeRenderPipelineState(descriptor: pdfHlBlitDesc)

        // 5. Lasso outline / selection marquee pipeline
        let lassoDesc = MTLRenderPipelineDescriptor()
        lassoDesc.label = "Notator.LassoOutline"
        lassoDesc.vertexFunction = library.makeFunction(name: "lasso_line_vert")
        lassoDesc.fragmentFunction = library.makeFunction(name: "lasso_line_frag")
        lassoDesc.colorAttachments[0].pixelFormat = pixelFormat
        lassoDesc.colorAttachments[0].isBlendingEnabled = true
        lassoDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        lassoDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        lassoDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        lassoDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        lassoDesc.binaryArchives = archives
        self.lassoLinePipeline = try device.makeRenderPipelineState(descriptor: lassoDesc)

        // 5b. Lasso corner scale & top rotation knob handles
        let lassoHandleDesc = MTLRenderPipelineDescriptor()
        lassoHandleDesc.label = "Notator.LassoHandle"
        lassoHandleDesc.vertexFunction = library.makeFunction(name: "lasso_handle_vert")
        lassoHandleDesc.fragmentFunction = library.makeFunction(name: "lasso_handle_frag")
        lassoHandleDesc.colorAttachments[0].pixelFormat = pixelFormat
        lassoHandleDesc.colorAttachments[0].isBlendingEnabled = true
        lassoHandleDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        lassoHandleDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        lassoHandleDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        lassoHandleDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        lassoHandleDesc.binaryArchives = archives
        self.lassoHandlePipeline = try device.makeRenderPipelineState(descriptor: lassoHandleDesc)

        // 6. 120Hz Hover Cursor / Tilted Nib Ellipse / Eraser Dashed Ring
        let hoverDesc = MTLRenderPipelineDescriptor()
        hoverDesc.label = "Notator.HoverCursor"
        hoverDesc.vertexFunction = library.makeFunction(name: "hover_cursor_vert")
        hoverDesc.fragmentFunction = library.makeFunction(name: "hover_cursor_frag")
        hoverDesc.colorAttachments[0].pixelFormat = pixelFormat
        hoverDesc.colorAttachments[0].isBlendingEnabled = true
        hoverDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        hoverDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        hoverDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        hoverDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        hoverDesc.binaryArchives = archives
        self.hoverCursorPipeline = try device.makeRenderPipelineState(descriptor: hoverDesc)

        // 7. 120Hz Translucent Architectural Straightedge / Ruler
        let rulerDesc = MTLRenderPipelineDescriptor()
        rulerDesc.label = "Notator.StraightedgeRuler"
        rulerDesc.vertexFunction = library.makeFunction(name: "ruler_vert")
        rulerDesc.fragmentFunction = library.makeFunction(name: "ruler_frag")
        rulerDesc.colorAttachments[0].pixelFormat = pixelFormat
        rulerDesc.colorAttachments[0].isBlendingEnabled = true
        rulerDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        rulerDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        rulerDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        rulerDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        rulerDesc.binaryArchives = archives
        self.rulerPipeline = try device.makeRenderPipelineState(descriptor: rulerDesc)

        #if !targetEnvironment(simulator)
        // Persist pipeline binaries to Library/Caches/notator_shaders_v6.metallib on physical devices.
        if let archive {
            for desc in [
                paperDesc, pdfPaperDesc, shadowDesc, inkDesc, hlAccumDesc,
                blitDesc, revealDesc, premulBlitDesc, screenDesc, pdfHlBlitDesc,
                lassoDesc, lassoHandleDesc, hoverDesc, rulerDesc,
            ] {
                try? archive.addRenderPipelineFunctions(descriptor: desc)
            }
            if let archiveURL {
                try? archive.serialize(to: archiveURL)
            }
        }
        #endif

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else {
            throw NSError(domain: "Notator.Metal", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create tile sampler"])
        }
        self.tileSampler = sampler

        let pdfSamplerDesc = MTLSamplerDescriptor()
        pdfSamplerDesc.minFilter = .linear
        pdfSamplerDesc.magFilter = .linear
        pdfSamplerDesc.mipFilter = .linear
        pdfSamplerDesc.sAddressMode = .clampToEdge
        pdfSamplerDesc.tAddressMode = .clampToEdge
        guard let pdfSampler = device.makeSamplerState(descriptor: pdfSamplerDesc) else {
            throw NSError(domain: "Notator.Metal", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PDF tile sampler"])
        }
        self.pdfTileSampler = pdfSampler
    }

    /// Maps the frozen 40-byte `NotatorInkVertex` C struct directly to Metal vertex attributes.
    private static func makeNotatorInkVertexDescriptor() -> MTLVertexDescriptor {
        precondition(MemoryLayout<NotatorInkVertex>.stride == 40, "NotatorInkVertex must match 40-byte C ABI stride")
        let vd = MTLVertexDescriptor()
        // position (x, y) @ 0
        vd.attributes[0].format = .float2
        vd.attributes[0].offset = 0
        vd.attributes[0].bufferIndex = 0
        // uv (u, v) @ 8
        vd.attributes[1].format = .float2
        vd.attributes[1].offset = 8
        vd.attributes[1].bufferIndex = 0
        // color (r, g, b, a) @ 16
        vd.attributes[2].format = .float4
        vd.attributes[2].offset = 16
        vd.attributes[2].bufferIndex = 0
        // edge_dist @ 32
        vd.attributes[3].format = .float
        vd.attributes[3].offset = 32
        vd.attributes[3].bufferIndex = 0
        // grain @ 36
        vd.attributes[4].format = .float
        vd.attributes[4].offset = 36
        vd.attributes[4].bufferIndex = 0

        vd.layouts[0].stride = MemoryLayout<NotatorInkVertex>.stride
        vd.layouts[0].stepFunction = .perVertex
        return vd
    }

    #if os(iOS) && !targetEnvironment(simulator)
    private static func binaryArchiveCacheURL() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent("notator_shaders_v6.metallib")
    }

    private static func openOrCreateBinaryArchive(device: MTLDevice, url: URL?) -> MTLBinaryArchive? {
        let desc = MTLBinaryArchiveDescriptor()
        if let url, FileManager.default.fileExists(atPath: url.path) {
            desc.url = url
        }
        do {
            return try device.makeBinaryArchive(descriptor: desc)
        } catch {
            logger.info("Binary archive cache miss; creating fresh archive.")
            desc.url = nil
            return try? device.makeBinaryArchive(descriptor: desc)
        }
    }
    #endif

    // MARK: - Complete Metal Shading Language Source

    static let mslSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct InkPassUniforms {
        float4x4 viewProj;
        float2 paperSize;
        float zoomScale;
        float opacityScale;
        float4 overrideColor;
        uint paperIsDark;
        uint _pad0;
        float2 _pad1;
    };

    struct PaperUniforms {
        float4 fillColor;
        float4 ruleColor;
        float4 marginColor;
        float2 tileOriginPage;
        float2 tileSizePage;
        float2 pageSize;
        float spacing;
        uint templateKind;
        float pixelsPerPoint;
        uint paperIsDark;
    };

    struct TileBlitUniforms {
        float2 clipOrigin;
        float2 clipSize;
        float alpha;
        float _pad0;
        float2 _pad1;
    };

    struct LassoUniforms {
        float4x4 viewProj;
        float4 color;
        float phase;
        float dashFreq;
        float2 _pad1;
    };

    struct LassoHandleUniforms {
        float2 viewportSize;
        float2 centerScreen;
        float radiusScreen;
        uint isRotationKnob;
        float2 _pad;
        float4 fillColor;
        float4 ringColor;
    };

    struct RulerUniforms {
        float2 viewportSize;
        float2 centerScreen;
        float2 sizeScreen;
        float angleRad;
        float pixelsPerPoint;
        uint isDark;
        uint isSnapped;
        float2 _pad;
        float4 fillColor;
        float4 borderColor;
        float4 tickColor;
        float4 accentColor;
    };

    struct HoverCursorUniforms {
        float2 viewportSize;
        float2 centerScreen;
        float2 radiiScreen;
        float2 shadowOffsetScreen;
        float  rotationRad;
        uint   cursorKind;
        float  zOffset;
        uint   paperIsDark;
        float4 ringColor;
        float4 fillColor;
        float4 contrastRingColor;
    };

    struct PaperShadowUniforms {
        float2 viewportSize;
        float2 pageOriginScreen;
        float2 pageSizeScreen;
        float4 shadowColor;
        float4 borderColor;
        float  shadowRadius;
        float  shadowOffsetY;
        float  cornerRadius;
        float  borderWidth;
    };

    // High-frequency organic cotton-paper tooth noise (smooth rotated 2-octave value noise, zero square blocks)
    inline float hash21(float2 p) {
        p = fract(p * float2(123.34, 456.21));
        p += dot(p, p + 45.32);
        return fract(p.x * p.y);
    }

    inline float valueNoise(float2 p) {
        float2 i = floor(p);
        float2 f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        float a = hash21(i);
        float b = hash21(i + float2(1.0, 0.0));
        float c = hash21(i + float2(0.0, 1.0));
        float d = hash21(i + float2(1.0, 1.0));
        return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
    }

    inline float paperTooth(float2 pagePos) {
        float coarse = valueNoise(pagePos * 1.45);
        // Rotated fine cotton fiber octave eliminates grid-aligned blocky artifacts at 300-500% zoom.
        float2 rot = float2(
            pagePos.x * 0.80 - pagePos.y * 0.60,
            pagePos.x * 0.60 + pagePos.y * 0.80
        );
        float fine = valueNoise(rot * 4.35 + float2(17.3, 9.1));
        return coarse * 0.58 + fine * 0.42;
    }

    inline float sdRoundedBox(float2 p, float2 b, float r) {
        float2 q = abs(p) - b + float2(r);
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    }

    // -------------------------------------------------------------------------
    // 1b. Tactile Paper Sheet Drop Shadow & 1px Hairline Border Shader
    // -------------------------------------------------------------------------

    struct PaperShadowOut {
        float4 position [[position]];
        float2 screenPos;
    };

    vertex PaperShadowOut paper_shadow_vert(uint vid [[vertex_id]],
                                            constant PaperShadowUniforms& u [[buffer(0)]]) {
        constexpr float2 unit[4] = {
            float2(0.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 0.0),
            float2(1.0, 1.0)
        };
        float pad = u.shadowRadius * 2.2 + abs(u.shadowOffsetY) + 4.0;
        float2 minPt = u.pageOriginScreen - float2(pad);
        float2 maxPt = u.pageOriginScreen + u.pageSizeScreen + float2(pad);
        float2 screen = mix(minPt, maxPt, unit[vid]);
        float2 ndc = float2(
            (screen.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0,
            1.0 - (screen.y / max(u.viewportSize.y, 1.0)) * 2.0
        );
        PaperShadowOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.screenPos = screen;
        return out;
    }

    fragment float4 paper_shadow_frag(PaperShadowOut in [[stage_in]],
                                      constant PaperShadowUniforms& u [[buffer(0)]]) {
        float2 halfExt = u.pageSizeScreen * 0.5;
        float2 center = u.pageOriginScreen + halfExt;

        // Soft ambient + elevation drop shadow behind the page
        float2 pShadow = in.screenPos - (center + float2(0.0, u.shadowOffsetY));
        float dShadow = sdRoundedBox(pShadow, halfExt, u.cornerRadius);
        float spread = max(u.shadowRadius, 1.0);
        float t = clamp(dShadow / spread, 0.0, 1.0);
        float shadowFalloff = (1.0 - t);
        shadowFalloff = shadowFalloff * shadowFalloff * (3.0 - 2.0 * shadowFalloff);
        float shadowAlpha = u.shadowColor.a * shadowFalloff * step(-2.0, dShadow);

        // Crisp 1px outer hairline framing the sheet against the desk
        float2 pEdge = in.screenPos - center;
        float dEdge = sdRoundedBox(pEdge, halfExt, u.cornerRadius);
        float borderAA = max(length(float2(dfdx(dEdge), dfdy(dEdge))) * 0.75, 0.45);
        float outerMask = 1.0 - smoothstep(u.borderWidth - borderAA, u.borderWidth + borderAA, dEdge);
        float outsidePage = smoothstep(-borderAA, borderAA, dEdge);
        float borderAlpha = u.borderColor.a * outerMask * outsidePage;

        float4 col = float4(u.shadowColor.rgb, shadowAlpha);
        col.rgb = mix(col.rgb, u.borderColor.rgb, borderAlpha / max(borderAlpha + shadowAlpha * (1.0 - borderAlpha), 0.001));
        col.a = borderAlpha + shadowAlpha * (1.0 - borderAlpha);
        if (col.a <= 0.002) {
            discard_fragment();
        }
        return col;
    }

    // -------------------------------------------------------------------------
    // 1. Procedural Vector Paper Template Shader
    // -------------------------------------------------------------------------

    struct QuadOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex QuadOut fullscreen_quad_vert(uint vid [[vertex_id]]) {
        constexpr float2 verts[4] = {
            float2(-1.0,  1.0),
            float2(-1.0, -1.0),
            float2( 1.0,  1.0),
            float2( 1.0, -1.0)
        };
        constexpr float2 uvs[4] = {
            float2(0.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 0.0),
            float2(1.0, 1.0)
        };
        QuadOut out;
        out.position = float4(verts[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    inline float4 paper_pattern(float2 pagePos, float4 color, constant PaperUniforms& u) {

        // 0=Blank, 1=Dotted(5mm), 2=RuledNarrow(6.5mm), 3=RuledStandard(8mm), 4=Grid(5mm), 5=Cornell
        if (u.templateKind == 0u || u.spacing <= 0.1) {
            return color;
        }

        float aa = max(0.55 / max(u.pixelsPerPoint, 0.25), 0.04);
        // At strip magnification, keep guidelines quieter than a fine nib.
        // Template pitch and baselines remain fixed in page space.
        float detail = smoothstep(2.25, 8.0, u.pixelsPerPoint);
        float lineHalf = max(mix(0.36, 0.19, detail), 0.5 / max(u.pixelsPerPoint, 0.5));
        float sp = u.spacing;

        bool inBody = (pagePos.x >= 24.0 && pagePos.x <= u.pageSize.x - 24.0 &&
                       pagePos.y >= 32.0 && pagePos.y <= u.pageSize.y - 28.0);

        if (u.templateKind == 1u) {
            if (inBody) {
                float2 cell = fmod(pagePos, sp);
                float2 delta = cell - float2(sp * 0.5);
                float dist = length(delta);
                float dotRadius = mix(0.85, 0.52, detail);
                float mask = 1.0 - smoothstep(dotRadius - aa, dotRadius + aa, dist);
                color = mix(color, u.ruleColor, mask * 0.95);
            }
        } else if (u.templateKind == 2u || u.templateKind == 3u) {
            float topHeader = 64.0;
            if (pagePos.y >= topHeader && pagePos.y <= u.pageSize.y - 28.0) {
                float dy = abs(fmod(pagePos.y - topHeader + sp * 0.5, sp) - sp * 0.5);
                float lineMask = 1.0 - smoothstep(lineHalf - aa, lineHalf + aa, dy);
                color = mix(color, u.ruleColor, lineMask);
            }
            float marginX = 68.0;
            float dm = abs(pagePos.x - marginX);
            float marginMask = 1.0 - smoothstep(lineHalf * 1.15 - aa, lineHalf * 1.15 + aa, dm);
            color = mix(color, u.marginColor, marginMask * 0.85);
        } else if (u.templateKind == 4u) {
            float dx = abs(fmod(pagePos.x + sp * 0.5, sp) - sp * 0.5);
            float dy = abs(fmod(pagePos.y + sp * 0.5, sp) - sp * 0.5);
            float mx = 1.0 - smoothstep(lineHalf - aa, lineHalf + aa, dx);
            float my = 1.0 - smoothstep(lineHalf - aa, lineHalf + aa, dy);
            color = mix(color, u.ruleColor, max(mx, my) * 0.85);
        } else if (u.templateKind == 5u) {
            float headerY = 76.0;
            float summaryY = u.pageSize.y - 126.0;
            float cueX = min(176.0, u.pageSize.x * 0.29);

            if (pagePos.y > headerY && pagePos.y < u.pageSize.y - 24.0) {
                if (pagePos.x >= cueX || pagePos.y >= summaryY) {
                    float dy = abs(fmod(pagePos.y - headerY + sp * 0.5, sp) - sp * 0.5);
                    float lineMask = 1.0 - smoothstep(lineHalf - aa, lineHalf + aa, dy);
                    color = mix(color, u.ruleColor, lineMask * 0.9);
                }
            }

            float dHeader = abs(pagePos.y - headerY);
            float dSummary = abs(pagePos.y - summaryY);
            float dCue = (pagePos.y >= headerY && pagePos.y <= summaryY)
                ? abs(pagePos.x - cueX)
                : 1000.0;
            float dDivider = min(min(dHeader, dSummary), dCue);
            float dividerMask = 1.0 - smoothstep(lineHalf * 1.35 - aa, lineHalf * 1.35 + aa, dDivider);
            color = mix(color, u.marginColor, dividerMask);
        }

        return color;
    }

    // Sample the fibres in fixed directions so they stay put as the wet edge passes.
    inline float sheetFibre(float2 p) {
        float2 a = float2(p.x * 0.5 - p.y * 0.866, p.x * 0.866 + p.y * 0.5);
        float2 b = float2(p.x * 0.5 + p.y * 0.866, p.y * 0.5 - p.x * 0.866);
        return valueNoise(a * float2(0.27, 0.11)) + valueNoise(b * float2(0.38, 0.086)) - 1.0;
    }

    fragment float4 paper_reveal_frag(QuadOut in [[stage_in]],
                                      texture2d<float> previous [[texture(0)]],
                                      constant float4& timing [[buffer(0)]],
                                      constant float4& sheet [[buffer(1)]]) {
        constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
        float t = timing.x;
        if (t >= 1.0) return float4(0.0);
        float3 old = previous.sample(linearSampler, in.uv).rgb;
        if (timing.y > 0.5) return float4(old, 1.0 - t);
        if (t <= 0.0) return float4(old, 1.0);

        // Start just left of the paper menu. Reserve the last bit of travel for
        // clearing the feathered edge at the far corner, even on a clipped page.
        float2 point = in.position.xy / timing.w - sheet.xy;
        float2 origin = sheet.zw * float2(0.46, 0.27);
        float reach = length(max(origin, sheet.zw - origin));
        float width = clamp(reach * 0.065, 14.0, 68.0);
        float radius = reach * t * (1.10 - 0.10 * t) + width * 1.5 * t * t * t;
        float lead = distance(point, origin) - radius;
        if (lead >= width * 1.25) return float4(old, 1.0);
        if (lead <= -width * 1.5) return float4(0.0);

        float grown = smoothstep(0.0, 2.5 * width, radius);
        float swell = valueNoise(point / (width * 3.1) + float2(7.1, 3.4)) - 0.5;
        float grain = valueNoise(point / (width * 0.55)) - 0.5;
        float edge = lead / width + swell * 0.78 * grown + grain * 0.15 + sheetFibre(point) * 0.085;
        float born = smoothstep(0.0, 0.045, t);
        float coverage = (1.0 - smoothstep(-0.42, 0.08, edge)) * born;

        // A narrow contact shadow and a soft outer wash distinguish two pale
        // stocks. Keep the writing in register on both sides of the boundary.
        float ahead = max(0.0, edge + 0.17);
        float contact = exp(-ahead * 12.0);
        float wash = 1.0 - smoothstep(0.0, 0.70, ahead);
        float shade = (0.095 * contact + 0.048 * wash) * timing.z * born;
        return float4(old * (1.0 - shade * float3(0.84, 0.95, 1.08)), 1.0 - coverage);
    }

    fragment float4 paper_template_frag(QuadOut in [[stage_in]],
                                        constant PaperUniforms& u [[buffer(0)]]) {
        float2 pagePos = u.tileOriginPage + in.uv * u.tileSizePage;
        float4 color = u.fillColor;
        float microTooth = (paperTooth(pagePos * 0.5) - 0.5) * 0.012;
        color.rgb = clamp(color.rgb + microTooth, 0.0, 1.0);
        return paper_pattern(pagePos, color, u);
    }

    fragment float4 pdf_paper_frag(QuadOut in [[stage_in]],
                                   texture2d<float> tex [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant PaperUniforms& u [[buffer(1)]]) {
        float2 pagePos = u.tileOriginPage + in.uv * u.tileSizePage;
        float3 paper = paper_pattern(pagePos, u.fillColor, u).rgb;
        float3 pdf = tex.sample(samp, in.uv).rgb;
        // Multiply on light paper. Screen the inverted PDF on charcoal.
        float3 result = u.paperIsDark != 0u ? 1.0 - pdf * (1.0 - paper) : pdf * paper;
        return float4(result, 1.0);
    }

    // -------------------------------------------------------------------------
    // 2. Analytic SDF Ink & Graphite Pencil Fragment Shader (40-byte NotatorInkVertex)
    // -------------------------------------------------------------------------

    struct InkVertIn {
        float2 position [[attribute(0)]];
        float2 uv       [[attribute(1)]];
        float4 color    [[attribute(2)]];
        float  edgeDist [[attribute(3)]];
        float  grain    [[attribute(4)]];
    };

    struct InkVertOut {
        float4 position [[position]];
        float2 pagePos;
        float2 uv;
        float4 color;
        float  edgeDist;
        float  grain;
    };

    vertex InkVertOut ink_stroke_vert(InkVertIn in [[stage_in]],
                                      constant InkPassUniforms& u [[buffer(1)]]) {
        InkVertOut out;
        out.position = u.viewProj * float4(in.position, 0.0, 1.0);
        out.pagePos = in.position;
        out.uv = in.uv;
        out.color = in.color;
        out.edgeDist = in.edgeDist;
        out.grain = in.grain;
        return out;
    }

    // Integrate 3/4 (1 - r²) along the portion of the segment inside the
    // unit contact disc. Splitting a straight line into more samples must
    // leave the deposit unchanged. A stationary point is one full imprint.
    inline float graphiteDeposit(float2 uv, float extent) {
        float h2 = saturate(1.0 - uv.y * uv.y);
        float span = extent - 1.0;
        if (span == 0.0) {
            return saturate(h2 - uv.x * uv.x);
        }
        float h = sqrt(h2);
        float lo = clamp(uv.x - span, -h, h);
        float hi = clamp(uv.x + span, -h, h);
        return 0.25 * (hi - lo) * (3.0 * h2 - hi * hi - hi * lo - lo * lo);
    }

    inline float graphiteTransfer(float2 page, float pixel, float load, float grain) {
        // Keep paper peaks fixed on the page. Fade unresolved fibers towards
        // the mean before they can sparkle during zoom or tile replacement.
        float2 p = float2(0.8 * page.x - 0.6 * page.y, 0.6 * page.x + 0.8 * page.y);
        float tooth = (valueNoise(p * float2(1.37, 1.93)) - 0.5) * (1.0 - smoothstep(0.28, 1.15, pixel));
        float fine = 1.0 - smoothstep(0.13, 0.58, pixel);
        if (fine > 0.0) {
            tooth += (valueNoise(page * float2(5.1, 4.3)) - 0.5) * fine * 1.1;
        }
        float contact = smoothstep(-0.46, 0.46, tooth + (load - 0.40) * 0.48);
        return mix(1.0, 0.32 + 1.16 * contact + 0.34 * tooth, grain);
    }

    fragment float4 ink_stroke_frag(InkVertOut in [[stage_in]],
                                    constant InkPassUniforms& u [[buffer(1)]]) {
        float4 baseColor = (u.overrideColor.a > 0.001) ? u.overrideColor : in.color;
        if (u.overrideColor.a <= 0.001) {
            float luma = dot(baseColor.rgb, float3(0.2126, 0.7152, 0.0722));
            float chroma = max(baseColor.r, max(baseColor.g, baseColor.b)) - min(baseColor.r, min(baseColor.g, baseColor.b));
            if (u.paperIsDark != 0u && luma < 0.25 && chroma < 0.08) {
                baseColor.rgb = float3(0.949, 0.941, 0.910); // Warm Ivory (#F2F0E8)
            } else if (u.paperIsDark == 0u && luma > 0.85 && chroma < 0.08) {
                baseColor.rgb = float3(0.102, 0.098, 0.094); // Obsidian Ink (#1A1918)
            }
        }
        float alpha;
        if (in.grain > 0.0) {
            float pixel = length(dfdx(in.pagePos));
            float2 dx = dfdx(in.uv), dy = dfdy(in.uv);
            float deposit;
            if (dot(dx, dx) + dot(dy, dy) > 0.5) {
                float2 a = 0.25 * (dx + dy), b = 0.25 * (dx - dy);
                deposit = 0.25 * (graphiteDeposit(in.uv + a, in.edgeDist)
                                + graphiteDeposit(in.uv - a, in.edgeDist)
                                + graphiteDeposit(in.uv + b, in.edgeDist)
                                + graphiteDeposit(in.uv - b, in.edgeDist));
            } else {
                deposit = graphiteDeposit(in.uv, in.edgeDist);
            }
            if (deposit <= 0.0) discard_fragment();
            float transfer = u.overrideColor.a > 0.001 ? 1.0 :
                graphiteTransfer(in.pagePos, pixel, baseColor.a, in.grain);
            // Source-over multiplies transmittance. Convert from optical
            // depth here so only real retracing darkens the stroke.
            alpha = 1.0 - pow(max(1.0 - baseColor.a, 0.001), deposit * transfer * u.opacityScale);
        } else {
            float sd = in.edgeDist - length(in.uv) * (in.edgeDist + 0.75);
            float grad = length(float2(dfdx(sd), dfdy(sd)));
            float aa = max(grad * 0.55, 0.002);
            float coverage = smoothstep(-aa, aa, sd);
            if (coverage <= 0.002) discard_fragment();
            alpha = baseColor.a * coverage * u.opacityScale;
        }
        return float4(baseColor.rgb, clamp(alpha, 0.0, 1.0));
    }

    // -------------------------------------------------------------------------
    // 3. Highlighter Behind-Ink Pass Shader
    // -------------------------------------------------------------------------

    fragment float4 highlighter_accum_frag(InkVertOut in [[stage_in]],
                                           constant InkPassUniforms& u [[buffer(1)]]) {
        float radial = length(in.uv);
        float sd = in.edgeDist - radial * (in.edgeDist + 0.75);
        float grad = length(float2(dfdx(sd), dfdy(sd)));
        float aa = max(grad * 0.60, 0.002);
        float coverage = smoothstep(-aa, aa, sd);
        if (coverage <= 0.002) {
            discard_fragment();
        }
        float4 baseColor = (u.overrideColor.a > 0.001) ? u.overrideColor : in.color;
        float targetAlpha = clamp(baseColor.a * coverage * u.opacityScale, 0.0, 0.65);
        return float4(baseColor.rgb * targetAlpha, targetAlpha);
    }

    // -------------------------------------------------------------------------
    // 4. Tile Blit Shader
    // -------------------------------------------------------------------------

    vertex QuadOut tile_blit_vert(uint vid [[vertex_id]],
                                  constant TileBlitUniforms& u [[buffer(0)]]) {
        constexpr float2 unit[4] = {
            float2(0.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 0.0),
            float2(1.0, 1.0)
        };
        float2 p = unit[vid];
        float2 clip = float2(
            u.clipOrigin.x + p.x * u.clipSize.x,
            u.clipOrigin.y - p.y * u.clipSize.y
        );
        QuadOut out;
        out.position = float4(clip, 0.0, 1.0);
        out.uv = p;
        return out;
    }

    fragment float4 tile_blit_frag(QuadOut in [[stage_in]],
                                   texture2d<float> tex [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant TileBlitUniforms& u [[buffer(0)]]) {
        float4 c = tex.sample(samp, in.uv);
        c.a *= u.alpha;
        return c;
    }

    fragment float4 opaque_tile_blit_frag(QuadOut in [[stage_in]],
                                          texture2d<float> tex [[texture(0)]],
                                          sampler samp [[sampler(0)]]) {
        float4 c = tex.sample(samp, in.uv);
        return float4(c.rgb, 1.0);
    }

    // Optical multiply factor for premultiplied accumulated highlighters over white PDF pages:
    // out = dst * (1 - a + premulRGB) preserves pure black PDF text at 100% contrast.
    fragment float4 pdf_highlighter_blit_frag(QuadOut in [[stage_in]],
                                              texture2d<float> tex [[texture(0)]],
                                              sampler samp [[sampler(0)]],
                                              constant TileBlitUniforms& u [[buffer(0)]]) {
        float4 c = tex.sample(samp, in.uv) * u.alpha;
        float3 tint = clamp(float3(1.0 - c.a) + c.rgb, 0.0, 1.0);
        return float4(tint, 1.0);
    }

    // -------------------------------------------------------------------------
    // 5. Lasso Marquee Line & Transform Handle Shaders
    // -------------------------------------------------------------------------

    struct LassoOut {
        float4 position [[position]];
        float  indexCoord;
    };

    vertex LassoOut lasso_line_vert(const device float2* pts [[buffer(0)]],
                                    constant LassoUniforms& u [[buffer(1)]],
                                    uint vid [[vertex_id]]) {
        LassoOut out;
        out.position = u.viewProj * float4(pts[vid], 0.0, 1.0);
        out.indexCoord = float(vid);
        return out;
    }

    fragment float4 lasso_line_frag(LassoOut in [[stage_in]],
                                    constant LassoUniforms& u [[buffer(1)]]) {
        if (u.dashFreq > 0.001) {
            float dash = step(0.0, sin((in.indexCoord + u.phase) * u.dashFreq));
            if (dash < 0.5) {
                discard_fragment();
            }
        }
        return u.color;
    }

    struct HandleOut {
        float4 position [[position]];
        float2 localScreen;
    };

    vertex HandleOut lasso_handle_vert(uint vid [[vertex_id]],
                                       constant LassoHandleUniforms& u [[buffer(0)]]) {
        constexpr float2 corner[4] = {
            float2(-1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0, -1.0),
            float2( 1.0,  1.0)
        };
        float extent = u.radiusScreen + 8.0;
        float2 local = corner[vid] * extent;
        float2 screen = u.centerScreen + local;
        float2 ndc = float2(
            (screen.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0,
            1.0 - (screen.y / max(u.viewportSize.y, 1.0)) * 2.0
        );
        HandleOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localScreen = local;
        return out;
    }

    fragment float4 lasso_handle_frag(HandleOut in [[stage_in]],
                                      constant LassoHandleUniforms& u [[buffer(0)]]) {
        float dist = length(in.localScreen);
        float r = u.radiusScreen;
        float aa = max(fwidth(dist), 0.65);

        // Soft drop shadow halo just outside handle rim
        float shadowDist = length(in.localScreen - float2(0.0, 1.2));
        float shadowAlpha = (1.0 - smoothstep(r - 0.5, r + 4.5, shadowDist)) * 0.22;

        float outerMask = 1.0 - smoothstep(r - aa, r + aa, dist);
        float ringThickness = 1.85;
        float innerMask = 1.0 - smoothstep(r - ringThickness - aa, r - ringThickness + aa, dist);

        float4 knob = mix(u.ringColor, u.fillColor, innerMask);
        if (u.isRotationKnob != 0u) {
            float dotMask = 1.0 - smoothstep(1.8 - aa, 1.8 + aa, dist);
            knob = mix(knob, u.ringColor, dotMask);
        }

        float4 col = mix(float4(0.08, 0.07, 0.06, shadowAlpha), knob, outerMask);
        if (col.a <= 0.005) {
            discard_fragment();
        }
        return col;
    }

    // -------------------------------------------------------------------------
    // 6. 120Hz Apple Pencil Hover Cursor (Tool-Accurate Nib + 3D Elevation Shadow)
    // -------------------------------------------------------------------------

    struct HoverOut {
        float4 position [[position]];
        float2 localScreen;
        float2 screenPos;
    };

    inline float hoverShapeSDF(float2 p, float2 r, uint kind) {
        // The ellipse approximation saturates at the radius. For a sub-point
        // eraser that would paint the entire cursor quad as part of the ring.
        if (kind == 0u && r.x == r.y) {
            return length(p) - r.x;
        }
        if (kind == 3u) {
            // Rounded flat chisel rectangle for Highlighter
            float corner = min(r.x, r.y) * 0.42;
            return sdRoundedBox(p, r, corner);
        }
        float2 pn = p / r;
        float lenN = length(pn);
        float gradLen = length(pn / r);
        return (lenN - 1.0) / max(gradLen, 0.0001);
    }

    vertex HoverOut hover_cursor_vert(uint vid [[vertex_id]],
                                      constant HoverCursorUniforms& u [[buffer(0)]]) {
        constexpr float2 corner[4] = {
            float2(-1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0, -1.0),
            float2( 1.0,  1.0)
        };
        float extent = max(u.radiiScreen.x, u.radiiScreen.y) + length(u.shadowOffsetScreen) + 18.0;
        float2 local = corner[vid] * extent;
        float2 screen = u.centerScreen + local;
        float2 ndc = float2(
            (screen.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0,
            1.0 - (screen.y / max(u.viewportSize.y, 1.0)) * 2.0
        );
        HoverOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localScreen = local;
        out.screenPos = screen;
        return out;
    }

    fragment float4 hover_cursor_frag(HoverOut in [[stage_in]],
                                      constant HoverCursorUniforms& u [[buffer(0)]]) {
        float c = cos(-u.rotationRad);
        float s = sin(-u.rotationRad);
        float2 r = max(u.radiiScreen, float2(u.cursorKind == 0u ? 0.01 : 2.0));
        float z = clamp(u.zOffset, 0.0, 1.0);
        // Stronger focus & contrast as Pencil descends toward the glass (`z -> 0`)
        float proximity = 1.0 - z * 0.48;

        // 1. Soft 3D elevation drop shadow shifted along Pencil tilt; tightens onto landing spot as z -> 0.
        float2 shadowLocal = in.localScreen - u.shadowOffsetScreen;
        float2 pShadow = float2(
            shadowLocal.x * c - shadowLocal.y * s,
            shadowLocal.x * s + shadowLocal.y * c
        );
        float shadowSdf = hoverShapeSDF(pShadow, r * (1.0 + z * 0.25), u.cursorKind);
        float shadowBlur = 2.4 + z * 10.0;
        float shadowFalloff = 1.0 - smoothstep(-1.5, shadowBlur, shadowSdf);
        float shadowOpacity = (u.paperIsDark != 0u ? 0.34 : 0.15) * (1.0 - z * 0.50);
        float shadowAlpha = shadowFalloff * shadowFalloff * shadowOpacity;
        float4 accum = float4(0.06, 0.05, 0.04, shadowAlpha);

        // 2. Primary tool-accurate nib silhouette centered on exact landing coordinate
        float2 p = float2(
            in.localScreen.x * c - in.localScreen.y * s,
            in.localScreen.x * s + in.localScreen.y * c
        );
        float sdf = hoverShapeSDF(p, r, u.cursorKind);
        float aa = max(length(float2(dfdx(sdf), dfdy(sdf))) * 0.72, 0.55);

        float fillMask = 1.0 - smoothstep(-aa, aa, sdf);
        float fillAlpha = u.fillColor.a * fillMask * proximity;

        // Graphite Pencil hover shows soft feathered paper-tooth shading inside the tilted footprint.
        if (u.cursorKind == 2u && fillMask > 0.001) {
            float tooth = paperTooth(in.screenPos * 0.65);
            float radialEdge = 1.0 - smoothstep(-r.y * 0.55, 0.0, sdf) * 0.45;
            fillAlpha *= mix(0.55, 1.0, tooth) * radialEdge;
        }

        // Composite inner ink preview over elevation shadow
        if (fillAlpha > 0.001) {
            float outA = fillAlpha + accum.a * (1.0 - fillAlpha);
            accum.rgb = (u.fillColor.rgb * fillAlpha + accum.rgb * accum.a * (1.0 - fillAlpha)) / max(outA, 0.0001);
            accum.a = outA;
        }

        // 3. Outer subtle contrast halo (+0.9pt outside nib ring) for crisp legibility over dark ink & paper
        float ringWidth = (u.cursorKind == 4u) ? 1.45 : 1.15;
        float ringMask = 1.0 - smoothstep(ringWidth * 0.5 - aa, ringWidth * 0.5 + aa, abs(sdf));
        float haloMask = 1.0 - smoothstep(0.65 - aa, 0.65 + aa, abs(sdf - 0.95));

        if (u.cursorKind == 4u) {
            float angle = atan2(p.y, p.x);
            float dash = step(0.0, sin(angle * 14.0));
            ringMask *= dash;
            haloMask *= dash;
        }

        float haloA = u.contrastRingColor.a * haloMask * proximity;
        if (haloA > 0.001) {
            float outA = haloA + accum.a * (1.0 - haloA);
            accum.rgb = (u.contrastRingColor.rgb * haloA + accum.rgb * accum.a * (1.0 - haloA)) / max(outA, 0.0001);
            accum.a = outA;
        }

        float ringA = u.ringColor.a * ringMask * proximity;
        if (ringA > 0.001) {
            float outA = ringA + accum.a * (1.0 - ringA);
            accum.rgb = (u.ringColor.rgb * ringA + accum.rgb * accum.a * (1.0 - ringA)) / max(outA, 0.0001);
            accum.a = outA;
        }

        if (accum.a <= 0.004) {
            discard_fragment();
        }
        return accum;
    }

    // -------------------------------------------------------------------------
    // 7. 120Hz Translucent Architectural Straightedge / Ruler Shader
    // -------------------------------------------------------------------------

    struct RulerOut {
        float4 position [[position]];
        float2 localUV; // (u along axis, v across thickness) in screen points
    };

    vertex RulerOut ruler_vert(uint vid [[vertex_id]],
                               constant RulerUniforms& u [[buffer(0)]]) {
        constexpr float2 corner[4] = {
            float2(-1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0, -1.0),
            float2( 1.0,  1.0)
        };
        float2 halfSize = u.sizeScreen * 0.5 + float2(14.0, 14.0);
        float2 local = corner[vid] * halfSize;
        float c = cos(u.angleRad);
        float s = sin(u.angleRad);
        float2 rotated = float2(
            local.x * c - local.y * s,
            local.x * s + local.y * c
        );
        float2 screen = u.centerScreen + rotated;
        float2 ndc = float2(
            (screen.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0,
            1.0 - (screen.y / max(u.viewportSize.y, 1.0)) * 2.0
        );
        RulerOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localUV = local;
        return out;
    }

    fragment float4 ruler_frag(RulerOut in [[stage_in]],
                               constant RulerUniforms& u [[buffer(0)]]) {
        float2 halfSize = u.sizeScreen * 0.5;
        float cornerR = 6.0;
        float sdf = sdRoundedBox(in.localUV, halfSize, cornerR);
        float aa = max(0.55 / max(u.pixelsPerPoint, 1.0), 0.45);

        // Soft floating elevation shadow outside the straightedge
        if (sdf > aa) {
            float shadowSdf = sdRoundedBox(in.localUV - float2(0.0, 2.5), halfSize, cornerR);
            float shadowAlpha = exp(-max(shadowSdf, 0.0) * 0.28) * (u.isDark != 0u ? 0.30 : 0.11);
            if (shadowAlpha <= 0.004) {
                discard_fragment();
            }
            return float4(0.08, 0.07, 0.06, shadowAlpha);
        }

        float bodyMask = 1.0 - smoothstep(-aa, aa, sdf);
        float4 col = u.fillColor;

        // Subtle architectural vertical sheen across ruler face
        float vNorm = clamp(in.localUV.y / max(halfSize.y, 1.0), -1.0, 1.0);
        float sheen = (u.isDark != 0u) ? (-vNorm * 0.018) : (-vNorm * 0.014);
        col.rgb = clamp(col.rgb + sheen, 0.0, 1.0);

        // Quiet hairline centerline + center registration mark
        float centerLine = 1.0 - smoothstep(0.35 - aa * 0.5, 0.35 + aa * 0.5, abs(in.localUV.y));
        float withinCenterSpan = step(abs(in.localUV.x), halfSize.x - 14.0);
        col.rgb = mix(col.rgb, u.tickColor.rgb, centerLine * withinCenterSpan * 0.16);

        float centerCross = (1.0 - smoothstep(0.55 - aa * 0.5, 0.55 + aa * 0.5, abs(in.localUV.x)))
            * (1.0 - smoothstep(5.5 - aa, 5.5 + aa, abs(in.localUV.y)));
        col.rgb = mix(col.rgb, u.isSnapped != 0u ? u.accentColor.rgb : u.tickColor.rgb, centerCross * 0.65);

        // Precision millimeter & centimeter tick marks along BOTH top and bottom edges
        float edgeInset = halfSize.y - abs(in.localUV.y);
        if (abs(in.localUV.x) <= halfSize.x - 10.0 && edgeInset >= 0.0 && edgeInset <= 15.0) {
            float minorStep = 8.0; // ~2.8mm visual spacing at 1x
            float tickIndex = round(in.localUV.x / minorStep);
            float tickPos = tickIndex * minorStep;
            float dx = abs(in.localUV.x - tickPos);

            int idxInt = abs(int(tickIndex));
            bool isMajor = (idxInt % 10) == 0;
            bool isMedium = (idxInt % 5) == 0;

            float tickLen = isMajor ? 12.5 : (isMedium ? 8.5 : 5.0);
            float tickHalfW = isMajor ? 0.62 : (isMedium ? 0.50 : 0.38);
            float tickStrength = isMajor ? 0.78 : (isMedium ? 0.56 : 0.36);

            float mx = 1.0 - smoothstep(tickHalfW - aa * 0.5, tickHalfW + aa * 0.5, dx);
            float my = 1.0 - smoothstep(tickLen - aa, tickLen + aa, edgeInset);
            float3 tickTint = (isMajor && u.isSnapped != 0u) ? mix(u.tickColor.rgb, u.accentColor.rgb, 0.45) : u.tickColor.rgb;
            col.rgb = mix(col.rgb, tickTint, mx * my * tickStrength);
        }

        // Crisp 1px hairline border + terracotta detent highlight along drawing edges
        float borderWidth = 1.0;
        float borderMask = (1.0 - smoothstep(borderWidth - aa, borderWidth + aa, abs(sdf))) * bodyMask;
        float drawingEdgeZone = step(halfSize.y - 2.2, abs(in.localUV.y)) * step(abs(in.localUV.x), halfSize.x - cornerR);
        float4 edgeColor = (u.isSnapped != 0u && drawingEdgeZone > 0.5) ? u.accentColor : u.borderColor;
        col.rgb = mix(col.rgb, edgeColor.rgb, borderMask * edgeColor.a);

        // Subtle terracotta inner glow strip on top & bottom edges when snapped to 0/45/90 deg detent
        if (u.isSnapped != 0u) {
            float snapStrip = (1.0 - smoothstep(1.2, 2.6, edgeInset)) * step(abs(in.localUV.x), halfSize.x - cornerR);
            col.rgb = mix(col.rgb, u.accentColor.rgb, snapStrip * 0.75);
        }

        col.a *= bodyMask;
        if (col.a <= 0.005) {
            discard_fragment();
        }
        return col;
    }
    """
}
