// Prints the current TIS input source; with an id argument (not "-"), selects that enabled source first.
import Carbon
let want = CommandLine.arguments[1]
let cur = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
func sid(_ s: TISInputSource) -> String { Unmanaged<CFString>.fromOpaque(TISGetInputSourceProperty(s, kTISPropertyInputSourceID)).takeUnretainedValue() as String }
print("before:", sid(cur))
if want != "-" {
  let list = TISCreateInputSourceList([kTISPropertyInputSourceID: want] as CFDictionary, false).takeRetainedValue() as! [TISInputSource]
  print("select:", list.first.map { TISSelectInputSource($0) } ?? -1)
  print("after:", sid(TISCopyCurrentKeyboardInputSource().takeRetainedValue()))
}
