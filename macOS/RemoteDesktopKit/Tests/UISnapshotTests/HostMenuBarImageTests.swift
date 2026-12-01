import AppKit
import HostCore
import Testing

// DKS-529: the host's menu bar marks, drawn off screen into bitmaps at @1x and @2x and checked pixel by pixel.

@Suite(.serialized) @MainActor struct HostMenuBarImageTests {
    private static let marked: [HostMenuIcon] = [.connecting, .active, .error]

    init() { MenuBarTemplate.load() }

    @Test func eachStateIsDrawnOnce() throws {
        var images: [ObjectIdentifier] = []
        for icon in [HostMenuIcon.idle] + Self.marked {
            let image = try #require(HostMenuBarImage.image(for: icon))
            #expect(HostMenuBarImage.image(for: icon) === image, "\(icon) 的图每次都重新生成")
            images.append(ObjectIdentifier(image))
        }
        #expect(Set(images).count == 4, "四种状态应该是四张不同的图")
        #expect(try #require(HostMenuBarImage.image(for: .idle)).isTemplate, "空闲时交给系统按模板着色")
    }

    /// The kept image is drawn when the menu bar draws it, so the monitor still takes the menu bar's colour.
    @Test func keptImageFollowsTheMenuBarAppearance() throws {
        let image = try #require(HostMenuBarImage.image(for: .active))
        // The left side of the monitor's frame, halfway down.
        let light = try Pixels(image, scale: 1, appearance: .aqua)[1, 7]
        let dark = try Pixels(image, scale: 1, appearance: .darkAqua)[1, 7]
        #expect(light.alphaComponent > 0.5 && light.brightnessComponent < 0.3, "浅色菜单栏上显示器应该是深色：\(light)")
        #expect(dark.alphaComponent > 0.5 && dark.brightnessComponent > 0.7, "深色菜单栏上显示器应该是浅色：\(dark)")
    }

    /// On the mark's middle row and column, the outermost pixels are opaque and the next ones out are empty, so the
    /// mark has no half-covered edge at either scale.
    @Test(arguments: [1, 2]) func markEdgesSitOnWholePixels(scale: Int) throws {
        let disc = HostMenuBadge.disc
        for icon in Self.marked {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let pixels = try Pixels(try #require(HostMenuBarImage.image(for: icon)), scale: scale,
                                        appearance: appearance)
                let s = CGFloat(scale)
                let (minX, maxX) = (Int(disc.minX * s), Int(disc.maxX * s) - 1)
                let (minY, maxY) = (Int(disc.minY * s), Int(disc.maxY * s) - 1)
                let (midX, midY) = (Int(disc.midX * s), Int(disc.midY * s))
                for (x, y) in [(minX, midY), (maxX, midY), (midX, minY), (midX, maxY)] {
                    #expect(pixels[x, y].alphaComponent > 0.9, "\(icon) @\(scale)x \(appearance.rawValue)：边缘像素 (\(x), \(y)) 只盖了一部分：\(pixels[x, y])")
                }
                // The monitor's edge where the gap is cut out of it may leave a trace, never more.
                for (x, y) in [(minX - 1, midY), (maxX + 1, midY), (midX, minY - 1), (midX, maxY + 1)] {
                    #expect(pixels[x, y].alphaComponent < 0.05, "\(icon) @\(scale)x \(appearance.rawValue)：标记外的像素 (\(x), \(y)) 不是空的：\(pixels[x, y])")
                }
            }
        }
    }

    /// Inside the error mark, away from its round rim, every pixel is plain orange or plain white: the exclamation
    /// mark's edges fall between pixels.
    @Test(arguments: [1, 2]) func exclamationMarkIsSharp(scale: Int) throws {
        let pixels = try Pixels(try #require(HostMenuBarImage.image(for: .error)), scale: scale, appearance: .aqua)
        let disc = HostMenuBadge.disc
        let s = CGFloat(scale)
        // Orange from the left of the disc's middle row, clear of the exclamation mark.
        let orange = pixels[Int((disc.minX + 1) * s), Int(disc.midY * s)]
        var white = 0
        for y in Int(disc.minY * s)..<Int(disc.maxY * s) {
            for x in Int(disc.minX * s)..<Int(disc.maxX * s) {
                let distance = hypot(CGFloat(x) + 0.5 - disc.midX * s, CGFloat(y) + 0.5 - disc.midY * s)
                guard distance < disc.width / 2 * s - 1.5 else { continue }
                let color = pixels[x, y]
                let isWhite = color.redComponent > 0.97 && color.greenComponent > 0.97 && color.blueComponent > 0.97
                let isOrange = abs(color.redComponent - orange.redComponent) < 0.02
                    && abs(color.greenComponent - orange.greenComponent) < 0.02
                    && abs(color.blueComponent - orange.blueComponent) < 0.02
                #expect(isWhite || isOrange, "@\(scale)x：感叹号边缘的像素 (\(x), \(y)) 是混出来的颜色：\(color)")
                if isWhite { white += 1 }
            }
        }
        #expect(white >= 2 * scale * scale, "@\(scale)x：感叹号只有 \(white) 个白色像素")
    }

    /// The connecting ring has a dark rim on a light menu bar, where yellow alone is hard to see, and is all
    /// yellow on a dark one.
    @Test(arguments: [1, 2]) func connectingRingStandsOutOnBothMenuBars(scale: Int) throws {
        let image = try #require(HostMenuBarImage.image(for: .connecting))
        let disc = HostMenuBadge.disc
        let s = CGFloat(scale)
        let (x, y) = (Int(disc.minX * s), Int(disc.midY * s))
        let lightRim = try Pixels(image, scale: scale, appearance: .aqua)[x, y]
        let darkRim = try Pixels(image, scale: scale, appearance: .darkAqua)[x, y]
        let lightBar = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        #expect(contrast(lightRim, lightBar) >= 3, "@\(scale)x：浅色菜单栏上圆环外沿对比度只有 \(contrast(lightRim, lightBar))")
        let darkBar = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.16, alpha: 1)
        #expect(contrast(darkRim, darkBar) >= 6, "@\(scale)x：深色菜单栏上圆环外沿对比度只有 \(contrast(darkRim, darkBar))")
        let hole = try Pixels(image, scale: scale, appearance: .aqua)[Int(disc.midX * s), y]
        #expect(hole.alphaComponent < 0.02, "@\(scale)x：圆环中间应该是空的：\(hole)")
    }

    /// The four states at @1x and @2x, magnified without smoothing, for the review (DKS-529):
    /// `.build/ui-snapshots/host-menu-bar-marks-light.png` and `-dark.png`.
    @Test func writesMagnifiedSheet() throws {
        let icons = [HostMenuIcon.idle] + Self.marked
        for (appearance, suffix, bar) in [(NSAppearance.Name.aqua, "light", 0.96), (.darkAqua, "dark", 0.16)] {
            let cell = 18 * 12, gap = 24
            let width = icons.count * (cell + gap) + gap, height = 2 * (cell + gap) + gap
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let sheet = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                               bytesPerRow: 0, space: space,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            sheet.setFillColor(CGColor(srgbRed: bar, green: bar, blue: bar, alpha: 1))
            sheet.fill(CGRect(x: 0, y: 0, width: width, height: height))
            sheet.interpolationQuality = .none
            for (column, icon) in icons.enumerated() {
                for (row, scale) in [1, 2].enumerated() {
                    let image = try #require(HostMenuBarImage.image(for: icon))
                    let pixels = try Pixels(image, scale: scale, appearance: appearance,
                                            template: image.isTemplate)
                    let x = gap + column * (cell + gap), y = height - (gap + row * (cell + gap)) - cell
                    sheet.draw(try #require(pixels.rep.cgImage), in: CGRect(x: x, y: y, width: cell, height: cell))
                }
            }
            let picture = try #require(sheet.makeImage())
            let png = try #require(NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]))
            try FileManager.default.createDirectory(at: Snapshot.directory, withIntermediateDirectories: true)
            try png.write(to: Snapshot.directory.appending(path: "host-menu-bar-marks-\(suffix).png"))
        }
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
