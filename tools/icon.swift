import AppKit
// draws the app icon: a frame that turns from soft to crisp
let n=1024.0, r=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1024,pixelsHigh:1024,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:r)
let bg=NSBezierPath(roundedRect:NSRect(x:100,y:100,width:824,height:824),xRadius:185,yRadius:185); NSGradient(starting:NSColor(white:0.17,alpha:1),ending:NSColor(white:0.05,alpha:1))!.draw(in:bg,angle:-90); bg.addClip()
func hills(_ c:[NSColor]){ c[0].setFill(); NSBezierPath(ovalIn:NSRect(x:590,y:590,width:150,height:150)).fill(); for (i,(x,h)) in [(330.0,430.0),(640,340)].enumerated(){ c[i+1].setFill(); let p=NSBezierPath(); p.move(to:NSPoint(x:x-330,y:270)); p.line(to:NSPoint(x:x,y:270+h)); p.line(to:NSPoint(x:x+330,y:270)); p.close(); p.fill() } }
let o=NSColor(red:1,green:0.62,blue:0.26,alpha:1)
for (x,w,c) in [(100.0,412.0,[NSColor(white:0.45,alpha:1),NSColor(white:0.32,alpha:1),NSColor(white:0.4,alpha:1)]),(512,412,[NSColor.white,o,NSColor(red:1,green:0.78,blue:0.45,alpha:1)])]{ NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect:NSRect(x:x,y:100,width:w,height:824)).addClip(); hills(c); NSGraphicsContext.restoreGraphicsState() }
NSColor.white.setFill(); NSBezierPath(rect:NSRect(x:506,y:170,width:12,height:684)).fill()
NSGraphicsContext.current!.flushGraphics(); try r.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
