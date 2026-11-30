import AppKit
import ImageIO
import CoreImage
import Metal
import MetalKit
import SwiftUI

// The lens, dispersion and highlight shader below is ported from
// AndroidLiquidGlass (https://github.com/Kyant0/AndroidLiquidGlass),
// Copyright 2025 Kyant, licensed under the Apache License, Version 2.0
// (http://www.apache.org/licenses/LICENSE-2.0). Changes: translated from AGSL
// to Metal, and merged into one pass over a shared backdrop texture.
//
// Liquid Glass in the style of that library: a rounded-rect SDF lens that bends the backdrop near each
// edge, seven-tap chromatic dispersion, vibrancy, and a specular rim. The
// shader is a direct port of that library's AGSL, compiled at runtime by the
// system Metal framework so the app still builds with plain swiftc.
//
// Usage: give a container `.liquidGlassBackdrop()` and mark each glass shape
// inside it with `.liquidGlass(cornerRadius:)`. The backdrop is the slice of
// the desktop picture behind the window, so the panel reads as clear glass.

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

    /// Renders the desktop picture behind this view with every
    /// `liquidGlass(cornerRadius:)` shape inside it drawn as glass.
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
        view.shapes = shapes
        view.isDark = isDark
        view.needsDisplay = true
    }
}

final class LiquidGlassMTKView: MTKView, MTKViewDelegate {
    var shapes: [LiquidGlassShape] = []
    var isDark = true

    private let renderer = LiquidGlassRenderer.shared
    private var backdrop: (sharp: MTLTexture, soft: MTLTexture)?
    private var backdropKey: String?
    private var observers: [NSObjectProtocol] = []

    init() {
        super.init(frame: .zero, device: LiquidGlassRenderer.shared?.device)
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = true
        framebufferOnly = true
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else { return }
        let refresh: (Notification) -> Void = { [weak self] _ in
            self?.backdropKey = nil
            self?.needsDisplay = true
        }
        for name in [NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification, NSWindow.didResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main, using: refresh))
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: refresh
        ))
        needsDisplay = true
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderer, let window, bounds.width > 0, bounds.height > 0 else { return }
        refreshBackdropIfNeeded(window: window, renderer: renderer)
        guard let backdrop,
              let pass = currentRenderPassDescriptor,
              let drawable = currentDrawable else { return }
        renderer.draw(
            shapes: shapes,
            size: bounds.size,
            scale: window.backingScaleFactor,
            isDark: isDark,
            backdrop: backdrop,
            pass: pass,
            drawable: drawable
        )
    }

    /// Crops the desktop picture to the part of the screen under the window,
    /// the way macOS fills the screen with it, and keeps a lightly blurred copy
    /// for the glass to refract.
    private func refreshBackdropIfNeeded(window: NSWindow, renderer: LiquidGlassRenderer) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let wallpaperURL = NSWorkspace.shared.desktopImageURL(for: screen)
        let key = "\(wallpaperURL?.path ?? "-")|\(window.frame)|\(screen.frame)|\(window.backingScaleFactor)"
        guard key != backdropKey else { return }
        backdropKey = key

        let scale = window.backingScaleFactor
        let pixelSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let image = Self.desktopSlice(
            url: wallpaperURL,
            windowFrame: window.convertToScreen(convert(bounds, to: nil)),
            screenFrame: screen.frame,
            pixelSize: pixelSize
        ) ?? Self.fallbackBackdrop(pixelSize: pixelSize)
        backdrop = image.flatMap { renderer.makeBackdropTextures(from: $0, blurRadius: 5 * scale) }
    }

    private static func desktopSlice(url: URL?, windowFrame: CGRect, screenFrame: CGRect, pixelSize: CGSize) -> CGImage? {
        guard let url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let wallpaper = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let imageSize = CGSize(width: wallpaper.width, height: wallpaper.height)
        // Aspect-fill the screen, exactly like the desktop does.
        let fill = max(screenFrame.width / imageSize.width, screenFrame.height / imageSize.height)
        let drawn = CGSize(width: imageSize.width * fill, height: imageSize.height * fill)
        let inset = CGPoint(x: (screenFrame.width - drawn.width) / 2, y: (screenFrame.height - drawn.height) / 2)
        let topLeft = CGPoint(x: windowFrame.minX - screenFrame.minX, y: screenFrame.maxY - windowFrame.maxY)
        let crop = CGRect(
            x: (topLeft.x - inset.x) / fill,
            y: (topLeft.y - inset.y) / fill,
            width: windowFrame.width / fill,
            height: windowFrame.height / fill
        ).integral
        guard let slice = wallpaper.cropping(to: crop) else { return nil }
        return resized(slice, to: pixelSize)
    }

    private static func resized(_ image: CGImage, to size: CGSize) -> CGImage? {
        let width = max(Int(size.width), 1), height = max(Int(size.height), 1)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Used when the desktop picture cannot be read (dynamic or video
    /// wallpapers): a soft colour field so the glass still has depth.
    private static func fallbackBackdrop(pixelSize: CGSize) -> CGImage? {
        let width = max(Int(pixelSize.width), 1), height = max(Int(pixelSize.height), 1)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let colors = [
            CGColor(red: 0.10, green: 0.16, blue: 0.32, alpha: 1),
            CGColor(red: 0.36, green: 0.18, blue: 0.42, alpha: 1),
            CGColor(red: 0.07, green: 0.30, blue: 0.34, alpha: 1)
        ] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 0.55, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        return context.makeImage()
    }
}

// MARK: - Renderer

final class LiquidGlassRenderer {
    static let shared = LiquidGlassRenderer()

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private let ciContext: CIContext

    private struct Uniforms {
        var size: SIMD2<Float>
        var scale: Float
        var shapeCount: Int32
        var refractionHeight: Float
        var refractionAmount: Float
        var dispersion: Float
        var backdropDim: Float
        var tint: SIMD4<Float>
        var saturation: Float
        var highlight: Float
        var padding: SIMD2<Float> = .zero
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
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.sampler = sampler
        self.ciContext = CIContext(mtlDevice: device)
    }

    func makeBackdropTextures(from image: CGImage, blurRadius: CGFloat) -> (sharp: MTLTexture, soft: MTLTexture)? {
        let loader = MTKTextureLoader(device: device)
        let options: [MTKTextureLoader.Option: Any] = [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft]
        let input = CIImage(cgImage: image)
        let blurred = input.clampedToExtent()
            .applyingGaussianBlur(sigma: blurRadius)
            .cropped(to: input.extent)
        guard let sharp = try? loader.newTexture(cgImage: image, options: options),
              let softImage = ciContext.createCGImage(blurred, from: input.extent),
              let soft = try? loader.newTexture(cgImage: softImage, options: options) else { return nil }
        return (sharp, soft)
    }

    func draw(
        shapes: [LiquidGlassShape],
        size: CGSize,
        scale: CGFloat,
        isDark: Bool,
        backdrop: (sharp: MTLTexture, soft: MTLTexture),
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
            refractionHeight: 14,
            refractionAmount: 22,
            dispersion: 1,
            backdropDim: isDark ? 0.62 : 0.9,
            tint: isDark ? SIMD4(0, 0, 0, 0.18) : SIMD4(1, 1, 1, 0.30),
            saturation: 1.5,
            highlight: isDark ? 0.55 : 0.8
        )
        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&shapeUniforms, length: MemoryLayout<ShapeUniform>.stride * shapeUniforms.count, index: 1)
        encoder.setFragmentTexture(backdrop.sharp, index: 0)
        encoder.setFragmentTexture(backdrop.soft, index: 1)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

// MARK: - Shader

/// Ported from AndroidLiquidGlass's `Shaders.kt` (RoundedRectSDF,
/// RoundedRectRefractionWithDispersionShaderString, DefaultHighlightShader),
/// adapted to sample one backdrop texture for every glass shape in a single
/// full-screen pass.
private let liquidGlassShaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 size;
    float scale;
    int shapeCount;
    float refractionHeight;
    float refractionAmount;
    float dispersion;
    float backdropDim;
    float4 tint;
    float saturation;
    float highlight;
    float2 padding;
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

static half4 sampleAt(texture2d<half> tex, sampler s, float2 point, float2 size) {
    return tex.sample(s, point / size);
}

fragment half4 liquidGlassFragment(
    VertexOut in [[stage_in]],
    constant Uniforms &u [[buffer(0)]],
    constant Shape *shapes [[buffer(1)]],
    texture2d<half> sharp [[texture(0)]],
    texture2d<half> soft [[texture(1)]],
    sampler s [[sampler(0)]]
) {
    float2 point = in.uv * u.size;
    half4 background = sampleAt(sharp, s, point, u.size);
    background.rgb *= half(u.backdropDim);

    for (int i = 0; i < u.shapeCount; i++) {
        Shape shape = shapes[i];
        float2 halfSize = shape.rect.zw * 0.5;
        float2 centered = point - (shape.rect.xy + halfSize);
        float radius = shape.radius;
        float sd = sdRoundedRect(centered, halfSize, radius);
        // One device pixel of anti-aliasing at the rim.
        float coverage = clamp(0.5 - sd * u.scale, 0.0, 1.0);
        if (coverage <= 0.0) { continue; }

        float gradRadius = min(radius * 1.5, min(halfSize.x, halfSize.y));
        float2 grad = gradSdRoundedRect(centered, halfSize, gradRadius);

        // Lens: bend the backdrop inward within refractionHeight of the edge.
        half4 color;
        float inner = min(sd, 0.0);
        if (-inner >= u.refractionHeight) {
            color = sampleAt(soft, s, point, u.size);
        } else {
            float d = circleMap(1.0 - -inner / u.refractionHeight) * -u.refractionAmount;
            float2 dir = normalize(grad);
            float2 refracted = point + d * dir;
            float dispersionIntensity = u.dispersion * ((centered.x * centered.y) / (halfSize.x * halfSize.y));
            float2 dispersed = d * dir * dispersionIntensity;

            color = half4(0.0);
            half4 red = sampleAt(soft, s, refracted + dispersed, u.size);
            color.r += red.r / 3.5; color.a += red.a / 7.0;
            half4 orange = sampleAt(soft, s, refracted + dispersed * (2.0 / 3.0), u.size);
            color.r += orange.r / 3.5; color.g += orange.g / 7.0; color.a += orange.a / 7.0;
            half4 yellow = sampleAt(soft, s, refracted + dispersed * (1.0 / 3.0), u.size);
            color.r += yellow.r / 3.5; color.g += yellow.g / 3.5; color.a += yellow.a / 7.0;
            half4 green = sampleAt(soft, s, refracted, u.size);
            color.g += green.g / 3.5; color.a += green.a / 7.0;
            half4 cyan = sampleAt(soft, s, refracted - dispersed * (1.0 / 3.0), u.size);
            color.g += cyan.g / 3.5; color.b += cyan.b / 3.0; color.a += cyan.a / 7.0;
            half4 blue = sampleAt(soft, s, refracted - dispersed * (2.0 / 3.0), u.size);
            color.b += blue.b / 3.0; color.a += blue.a / 7.0;
            half4 purple = sampleAt(soft, s, refracted - dispersed, u.size);
            color.r += purple.r / 7.0; color.b += purple.b / 3.0; color.a += purple.a / 7.0;
        }

        // Vibrancy, then a light tint so text on the glass stays legible.
        half luminance = dot(color.rgb, half3(0.2126, 0.7152, 0.0722));
        color.rgb = mix(half3(luminance), color.rgb, half(u.saturation));
        color.rgb = mix(color.rgb, half3(u.tint.rgb), half(u.tint.a));

        // Specular rim: brightest where the edge faces the light (top-left
        // and, mirrored, bottom-right), within ~1.5pt of the edge.
        float2 light = normalize(float2(-1.0, -1.0));
        float facing = pow(abs(dot(grad, light)), 2.0);
        float rim = smoothstep(-1.6, -0.2, sd) * facing * u.highlight;
        color.rgb += half3(rim);

        background = mix(background, color, half(coverage));
    }
    background.a = 1.0;
    return background;
}
"""#
