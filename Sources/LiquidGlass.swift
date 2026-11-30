import AppKit
import Metal
import MetalKit
import SwiftUI

// Liquid Glass tiles for the menu bar dashboard.
//
// The rounded-rect SDF, its gradient, and the circle-mapped edge profile are
// ported from AndroidLiquidGlass (https://github.com/Kyant0/AndroidLiquidGlass),
// Copyright 2025 Kyant, licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Changes: translated from AGSL
// to Metal, and the profile drives a procedural bevel and specular rim instead
// of refracting a captured backdrop, so nothing but glass is drawn.
//
// The shader compiles at runtime through the system Metal framework, so the
// app still builds with plain swiftc and no Metal toolchain.
//
// Usage: give a container `.liquidGlassBackdrop()` and mark each glass shape
// inside it with `.liquidGlass(cornerRadius:)`. Outside the shapes the view is
// clear, so the window's own translucent background shows through.

// MARK: - Public modifiers

extension View {
    /// Marks this view's frame as a Liquid Glass shape for the nearest
    /// `liquidGlassBackdrop()` container to render.
    func liquidGlass(cornerRadius: CGFloat) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: LiquidGlassShapesKey.self,
                    value: [LiquidGlassShape(
                        frame: proxy.frame(in: .named(LiquidGlassShapesKey.space)),
                        cornerRadius: cornerRadius
                    )]
                )
            }
        }
    }

    /// Draws every `liquidGlass(cornerRadius:)` shape inside this view.
    func liquidGlassBackdrop() -> some View {
        modifier(LiquidGlassBackdropModifier())
    }
}

struct LiquidGlassShape: Equatable {
    var frame: CGRect
    var cornerRadius: CGFloat
}

private struct LiquidGlassShapesKey: PreferenceKey {
    static let space = "liquidGlassBackdrop"
    static let defaultValue: [LiquidGlassShape] = []
    static func reduce(value: inout [LiquidGlassShape], nextValue: () -> [LiquidGlassShape]) {
        value.append(contentsOf: nextValue())
    }
}

private struct LiquidGlassBackdropModifier: ViewModifier {
    @State private var shapes: [LiquidGlassShape] = []
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: LiquidGlassShapesKey.space)
            .onPreferenceChange(LiquidGlassShapesKey.self) { shapes = $0 }
            .background {
                LiquidGlassView(shapes: shapes, isDark: colorScheme == .dark)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
    }
}

// MARK: - Metal view

private struct LiquidGlassView: NSViewRepresentable {
    let shapes: [LiquidGlassShape]
    let isDark: Bool

    func makeNSView(context: Context) -> LiquidGlassMTKView {
        LiquidGlassMTKView()
    }

    func updateNSView(_ view: LiquidGlassMTKView, context: Context) {
        // SwiftUI calls this on every parent update; the shader only needs to
        // run when something it draws changed. Resizes redraw on their own.
        guard view.shapes != shapes || view.isDark != isDark else { return }
        view.shapes = shapes
        view.isDark = isDark
        view.needsDisplay = true
    }
}

final class LiquidGlassMTKView: MTKView, MTKViewDelegate {
    var shapes: [LiquidGlassShape] = []
    var isDark = true

    init() {
        super.init(frame: .zero, device: LiquidGlassRenderer.shared?.device)
        colorPixelFormat = .bgra8Unorm
        layer?.isOpaque = false
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        // Draw only when the shapes change, never on a timer.
        isPaused = true
        enableSetNeedsDisplay = true
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderer = LiquidGlassRenderer.shared,
              bounds.width > 0, bounds.height > 0,
              let pass = currentRenderPassDescriptor,
              let drawable = currentDrawable else { return }
        renderer.draw(
            shapes: shapes,
            size: bounds.size,
            scale: window?.backingScaleFactor ?? 2,
            isDark: isDark,
            pass: pass,
            drawable: drawable
        )
    }
}

// MARK: - Renderer

final class LiquidGlassRenderer {
    static let shared = LiquidGlassRenderer()

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    private struct Uniforms {
        var size: SIMD2<Float>
        var scale: Float
        var shapeCount: Int32
        var fill: SIMD4<Float>
        var bevelWidth: Float
        var bevel: Float
        var sheen: Float
        var highlight: Float
    }

    private struct ShapeUniform {
        var rect: SIMD4<Float>
        var radius: Float
        var padding: SIMD3<Float> = .zero
    }

    private static let maxShapes = 24

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: liquidGlassShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "liquidGlassVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "liquidGlassFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            NSLog("LiquidGlass: shader compile failed: \(error)")
            return nil
        }
        self.device = device
        self.queue = queue
    }

    func draw(
        shapes: [LiquidGlassShape],
        size: CGSize,
        scale: CGFloat,
        isDark: Bool,
        pass: MTLRenderPassDescriptor,
        drawable: CAMetalDrawable
    ) {
        var shapeUniforms = shapes.prefix(Self.maxShapes).map {
            ShapeUniform(
                rect: SIMD4(Float($0.frame.minX), Float($0.frame.minY), Float($0.frame.width), Float($0.frame.height)),
                radius: Float(min($0.cornerRadius, min($0.frame.width, $0.frame.height) / 2))
            )
        }
        if shapeUniforms.isEmpty {
            shapeUniforms.append(ShapeUniform(rect: .zero, radius: 0))
        }
        var uniforms = Uniforms(
            size: SIMD2(Float(size.width), Float(size.height)),
            scale: Float(scale),
            shapeCount: Int32(min(shapes.count, Self.maxShapes)),
            fill: isDark ? SIMD4(1, 1, 1, 0.07) : SIMD4(1, 1, 1, 0.45),
            bevelWidth: 12,
            bevel: isDark ? 0.10 : 0.14,
            sheen: isDark ? 0.05 : 0.12,
            highlight: isDark ? 0.5 : 0.9
        )
        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&shapeUniforms, length: MemoryLayout<ShapeUniform>.stride * shapeUniforms.count, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

// MARK: - Shader

private let liquidGlassShaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 size;
    float scale;
    int shapeCount;
    float4 fill;
    float bevelWidth;
    float bevel;
    float sheen;
    float highlight;
};

struct Shape {
    float4 rect;
    float radius;
    float3 padding;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut liquidGlassVertex(uint vid [[vertex_id]]) {
    float2 positions[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VertexOut out;
    out.position = float4(positions[vid], 0, 1);
    out.uv = float2(positions[vid].x * 0.5 + 0.5, 1.0 - (positions[vid].y * 0.5 + 0.5));
    return out;
}

// From AndroidLiquidGlass's RoundedRectSDF.
static float sdRoundedRect(float2 coord, float2 halfSize, float radius) {
    float2 cornerCoord = abs(coord) - (halfSize - float2(radius));
    float outside = length(max(cornerCoord, 0.0)) - radius;
    float inside = min(max(cornerCoord.x, cornerCoord.y), 0.0);
    return outside + inside;
}

static float2 gradSdRoundedRect(float2 coord, float2 halfSize, float radius) {
    float2 cornerCoord = abs(coord) - (halfSize - float2(radius));
    if (cornerCoord.x >= 0.0 || cornerCoord.y >= 0.0) {
        return sign(coord) * normalize(max(cornerCoord, 0.0));
    }
    float gradX = step(cornerCoord.y, cornerCoord.x);
    return sign(coord) * float2(gradX, 1.0 - gradX);
}

static float circleMap(float x) {
    return 1.0 - sqrt(1.0 - x * x);
}

// Premultiplied "over".
static float4 over(float4 top, float4 bottom) {
    return top + bottom * (1.0 - top.a);
}

fragment half4 liquidGlassFragment(
    VertexOut in [[stage_in]],
    constant Uniforms &u [[buffer(0)]],
    constant Shape *shapes [[buffer(1)]]
) {
    float2 point = in.uv * u.size;
    float4 result = float4(0.0);

    for (int i = 0; i < u.shapeCount; i++) {
        Shape shape = shapes[i];
        float2 halfSize = shape.rect.zw * 0.5;
        float2 centered = point - (shape.rect.xy + halfSize);
        float radius = shape.radius;
        float sd = sdRoundedRect(centered, halfSize, radius);
        float coverage = clamp(0.5 - sd * u.scale, 0.0, 1.0);
        if (coverage <= 0.0) { continue; }

        float gradRadius = min(radius * 1.5, min(halfSize.x, halfSize.y));
        float2 normal = normalize(gradSdRoundedRect(centered, halfSize, gradRadius));
        float lit = dot(normal, normalize(float2(-1.0, -1.0)));

        // Body: a faint translucent fill with a soft top-down sheen.
        float sheen = 1.0 - clamp((point.y - shape.rect.y) / shape.rect.w, 0.0, 1.0);
        float4 glass = float4(u.fill.rgb, 1.0) * (u.fill.a + sheen * sheen * u.sheen);

        // Bevel: the lens profile near the edge catches light on the lit side
        // and falls into shadow on the far side, which reads as thickness.
        float edge = clamp(1.0 - (-min(sd, 0.0) / u.bevelWidth), 0.0, 1.0);
        float profile = circleMap(edge);
        float bevelAlpha = profile * abs(lit) * u.bevel;
        float3 bevelColor = lit > 0.0 ? float3(1.0) : float3(0.0);
        glass = over(float4(bevelColor * bevelAlpha, bevelAlpha), glass);

        // Specular rim along the edges facing the light (and, mirrored, away).
        float rim = smoothstep(-1.6, -0.2, sd) * pow(abs(lit), 2.0) * u.highlight;
        glass = over(float4(float3(rim), rim), glass);

        result = over(glass * coverage, result);
    }
    return half4(result);
}
"""#
