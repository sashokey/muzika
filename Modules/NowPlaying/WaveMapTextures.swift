import CoreImage
import Metal

@MainActor
final class WaveMapTextures {
    private static let width = WaveHeightField.width
    private static let height = WaveHeightField.height
    private static let rowBytes = width * 4

    private let heightTexture: any MTLTexture
    private let lightingTexture: any MTLTexture

    init?(device: any MTLDevice) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: Self.width, height: Self.height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let heightTexture = device.makeTexture(descriptor: descriptor),
              let lightingTexture = device.makeTexture(descriptor: descriptor) else { return nil }
        self.heightTexture = heightTexture
        self.lightingTexture = lightingTexture
    }

    func upload(_ surface: WaveHeightField.Surface) -> WaveScene.Maps? {
        guard Self.replace(heightTexture, with: surface.height),
              Self.replace(lightingTexture, with: surface.lighting),
              let height = CIImage(mtlTexture: heightTexture, options: [.colorSpace: NSNull()]),
              let lighting = CIImage(mtlTexture: lightingTexture, options: [.colorSpace: WaveScene.colorSpace]) else { return nil }
        return WaveScene.Maps(height: height.oriented(.downMirrored), lighting: lighting.oriented(.downMirrored))
    }

    private static func replace(_ texture: any MTLTexture, with bytes: Data) -> Bool {
        guard bytes.count == rowBytes * height else { return false }
        return unsafe bytes.withUnsafeBytes {
            guard let start = $0.baseAddress else { return false }
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                   withBytes: start, bytesPerRow: rowBytes)
            return true
        }
    }
}
