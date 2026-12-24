import AppKit
// Draws the icon: a play mark that turns from loose pixels into a crisp shape. usage: icon out.png [full]
// "full" fills the whole square, for favicons; without it the picture has the margin macOS expects.
let full=CommandLine.arguments.count>2, r=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1024,pixelsHigh:1024,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
let ctx=NSGraphicsContext(bitmapImageRep:r)!; NSGraphicsContext.current=ctx
if full { let t=NSAffineTransform(); t.translateX(by:512,yBy:512); t.scale(by:1024/824.0); t.translateX(by:-512,yBy:-512); t.concat() }
let bg=NSBezierPath(roundedRect:NSRect(x:100,y:100,width:824,height:824),xRadius:185,yRadius:185)
NSGradient(starting:NSColor(srgbRed:1,green:0.70,blue:0.28,alpha:1),ending:NSColor(srgbRed:0.93,green:0.33,blue:0.12,alpha:1))!.draw(in:bg,angle:-90); bg.addClip()
let a=NSPoint(x:330,y:772), b=NSPoint(x:330,y:252), c=NSPoint(x:800,y:512), tri=NSBezierPath(); tri.move(to:a); tri.line(to:b); tri.line(to:c); tri.close(); tri.lineJoinStyle = .round; tri.lineWidth=44
NSColor.white.set(); let s=88.0, split=506.0
ctx.saveGraphicsState(); NSBezierPath(rect:NSRect(x:split,y:0,width:600,height:1024)).addClip(); tri.fill(); tri.stroke(); ctx.restoreGraphicsState()
for (col,g) in [(1,8.0),(2,20.0),(3,34.0)] { let x=split-Double(col)*s; for row in -4..<4 { let y=512+Double(row)*s, m=x+s/2, h=(800-m)*260/470+22
  if abs(y+s/2-512)<h { NSBezierPath(rect:NSRect(x:x+g/2,y:y+g/2,width:s-g,height:s-g)).fill() } } }
ctx.flushGraphics(); try r.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
