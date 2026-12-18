// Run from the repository root with swift scripts/make-social-cover.swift
import AppKit
let art = NSImage(contentsOfFile:"Sources/MarkNote/Resources/mauve-dusk-welcome.jpg")!
let rect = NSMakeRect(0,0,1280,640)
let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1280,pixelsHigh:640,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:bitmap)
art.draw(in:rect)
let ink = NSColor(srgbRed:0.09,green:0.055,blue:0.17,alpha:1)
NSGradient(colors:[ink.withAlphaComponent(0.96),ink.withAlphaComponent(0.86),ink.withAlphaComponent(0.65),ink.withAlphaComponent(0)])!.draw(in:NSMakeRect(0,0,780,640),angle:0)
let peach = NSColor(srgbRed:1,green:0.82,blue:0.72,alpha:1)
func label(_ text:String,_ x:CGFloat,_ y:CGFloat,_ font:String,_ size:CGFloat,_ color:NSColor,_ spacing:CGFloat=0) {
    (text as NSString).draw(at:NSPoint(x:x,y:y),withAttributes:[.font:NSFont(name:font,size:size) ?? NSFont.systemFont(ofSize:size),.foregroundColor:color,.kern:spacing])
}
label("✦",78,486,"HiraginoSansGB-W3",26,peach)
label("MARKNOTE   /   macOS",117,491,"AvenirNext-DemiBold",17,peach,3)
label("随手",68,286,"STSongti-SC-Bold",148,.white,8)
label("把灵感写进日常。",80,232,"STSongti-SC-Regular",36,peach,3)
peach.setFill()
NSMakeRect(82,184,58,2).fill()
label("Local-first Markdown notes",80,116,"Georgia-Italic",30,.white)
label("素材采集   ·   灵感板   ·   写作",82,78,"HiraginoSansGB-W3",18,.white,2)
try bitmap.representation(using:.jpeg,properties:[.compressionFactor:0.91])!.write(to:URL(fileURLWithPath:"docs/showcase/social.jpg"))
