#!/usr/bin/env swift
// Rasterizes WebExtension/images/icon-128.svg into the `icons` PNG sizes the manifest
// references.
//
// The PNGs must keep their alpha channel. `icon-*.png` is a rounded square, so
// flattening it onto white (which is what `qlmanage -t` does, and what an earlier
// hand-made pass did) fills the rounded corners with opaque white -- Safari's dark-mode
// Settings > Extensions list then shows a light square box around the icon.
//
// `action-icon-*.png` (the toolbar icon, from icon-toolbar.svg) is deliberately NOT
// rendered here: its glyph is near-black, so it relies on the baked-in white background
// to stay legible on a dark Safari toolbar. Recolor icon-toolbar.svg before adding it.
//
// Usage: swift Scripts/render-icons.swift [repo-root]

import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let imagesDirectory = root.appendingPathComponent("WebExtension/images")

let jobs: [(source: String, prefix: String, sizes: [Int])] = [
    ("icon-128.svg", "icon", [16, 19, 32, 38, 48, 96, 128]),
]

func render(_ image: NSImage, size: Int) -> Data {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: size * 4,
        bitsPerPixel: 32
    ) else { fatalError("could not allocate \(size)x\(size) bitmap") }

    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    // No background fill: the context starts fully transparent and stays that way
    // outside the rounded-rect clip in the SVG.
    image.draw(
        in: NSRect(x: 0, y: 0, width: size, height: size),
        from: .zero,
        operation: .sourceOver,
        fraction: 1.0
    )
    NSGraphicsContext.restoreGraphicsState()

    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("could not encode \(size)x\(size) PNG")
    }
    return data
}

for job in jobs {
    let sourceURL = imagesDirectory.appendingPathComponent(job.source)
    guard let image = NSImage(contentsOf: sourceURL) else {
        fatalError("could not read \(sourceURL.path)")
    }
    for size in job.sizes {
        let outputURL = imagesDirectory.appendingPathComponent("\(job.prefix)-\(size).png")
        try! render(image, size: size).write(to: outputURL)
        print("wrote \(outputURL.lastPathComponent)")
    }
}
