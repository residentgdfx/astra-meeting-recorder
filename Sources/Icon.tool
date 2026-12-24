import AppKit
for p in [16,32,128,256,512] {
    for factor in [1,2] {
        let dim = p*factor
        let bmp = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:dim,pixelsHigh:dim,bitsPerSample:8,
            samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:bmp)
        let scale = CGFloat(dim)/1024
        NSGraphicsContext.current!.cgContext.scaleBy(x:scale,y:scale)
        let shape = NSBezierPath(roundedRect:NSRect(x:92,y:92,width:840,height:840),xRadius:185,yRadius:185)
        NSGradient(starting:NSColor(srgbRed:0.25,green:0.59,blue:1,alpha:1),
                   ending:NSColor(srgbRed:0.5,green:0.23,blue:0.95,alpha:1))!.draw(in:shape,angle:-45)
        NSColor.white.setFill()
        for (i,height) in [117,265,467,315,164,313,138].enumerated() {
            let rect = NSRect(x:219+i*87,y:512-height/2,width:64,height:height)
            NSBezierPath(roundedRect:rect,xRadius:32,yRadius:32).fill()
        }
        NSColor(srgbRed:1,green:0.79,blue:0.93,alpha:1).setFill()
        NSBezierPath(ovalIn:NSRect(x:698,y:703,width:105,height:105)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = ".build/Meeting.iconset/icon_\(p)x\(p)"+(factor==2 ? "@2x" : "")+".png"
        try bmp.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:name))
    }
}
func be(_ size: Int) -> Data {
    var i = UInt32(size).bigEndian
    return withUnsafeBytes(of:&i) { Data($0) }
}
var icons = Data()
for (code,stem) in [("icp4","16x16"),("ic11","16x16@2x"),("icp5","32x32"),("ic12","32x32@2x"),
                    ("ic07","128x128"),("ic13","128x128@2x"),("ic08","256x256"),("ic14","256x256@2x"),
                    ("ic09","512x512"),("ic10","512x512@2x")] {
    let file = try Data(contentsOf:URL(fileURLWithPath:".build/Meeting.iconset/icon_"+stem+".png"))
    icons += Data(code.utf8) + be(file.count+8) + file
}
try (Data("icns".utf8) + be(icons.count+8) + icons).write(to:URL(fileURLWithPath:".build/Meeting.icns"))
