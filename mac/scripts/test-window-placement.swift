import Foundation
import CoreGraphics
import ApplicationServices
func emit(_ type: String, _ fields: [String:Any]) {}
@main struct LayoutTests {
    static func main() {
        let usable = CGRect(x: -1600, y: 25, width: 1600, height: 1000)
        let current = CGRect(x: -1000,y:200,width:500,height:500)
        precondition(layoutFrame("top_right",usable:usable,current:current) == CGRect(x:-800,y:25,width:800,height:500))
        precondition(layoutFrame("top_half",usable:usable,current:current) == CGRect(x:-1600,y:25,width:1600,height:500))
        precondition(layoutFrame("bottom_half",usable:usable,current:current) == CGRect(x:-1600,y:525,width:1600,height:500))
        precondition(layoutFrame("bottom_left",usable:usable,current:current) == CGRect(x:-1600,y:525,width:800,height:500))
        precondition(layoutFrame("maximize",usable:usable,current:current) == usable)
        precondition(layoutFrame("arbitrary",usable:usable,current:current) == nil)
        precondition(boundsMatch(usable,usable))
        precondition(boundsMatch(usable.offsetBy(dx: 4,dy: -4),usable))
        precondition(!boundsMatch(CGRect(x:-1600,y:25,width:1700,height:1000),usable))
        precondition(!boundsMatch(usable.offsetBy(dx: 1600,dy: 0),usable))
        let source = CGRect(x:0,y:0,width:2000,height:1200)
        let destination = CGRect(x:-3000,y:-1600,width:3000,height:1600)
        let transferred = transferredFrame(CGRect(x:500,y:300,width:1000,height:600),from:source,to:destination)
        precondition(transferred == CGRect(x:-2000,y:-1100,width:1000,height:600))
        precondition(transferredFrame(CGRect(x:0,y:0,width:4000,height:3000),from:source,to:destination) == destination)
        // Simulate a display-dependent width clamp and an app shifting its
        // origin during resize: both require move, resize, final move.
        var onDestination = false
        var placed = false
        var width = 500.0
        let result = embeddedFrameAdjustment(allowed: {true}, move: {
            onDestination = true; placed = true; return .success
        }, resize: {
            width = min(3000.0, onDestination ? 3000.0 : 1500.0)
            placed = false
            return .success
        }, readEnhancedUI: {nil}, writeEnhancedUI: {_ in .success}, assistiveTechnology: false)
        precondition(width == 3000 && placed && result.moved == .success && result.resized == .success)
        print("Window geometry passed, including negative monitor coordinates and work-area inset.")
    }
}
