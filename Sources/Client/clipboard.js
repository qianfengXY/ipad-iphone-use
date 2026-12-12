// Mac pasteboard helper for iPad Use (run with: osascript -l JavaScript clipboard.js <cmd> ...).
//   count                -> changeCount
//   save <dir>           -> keep every item and type of the current clipboard in <dir>; prints changeCount
//   restore <dir>        -> put the saved items back
//   image <file>         -> clipboard = that image file; prints changeCount
//   text <file>          -> clipboard = UTF-8 text read from <file>; prints changeCount
ObjC.import("AppKit");
ObjC.import("Foundation");

function run(argv) {
  var pb = $.NSPasteboard.generalPasteboard;
  var cmd = argv[0];
  var fm = $.NSFileManager.defaultManager;
  if (cmd === "count") return String(pb.changeCount);
  if (cmd === "save") {
    var dir = argv[1];
    fm.createDirectoryAtPathWithIntermediateDirectoriesAttributesError($(dir), true, $(), null);
    var items = pb.pasteboardItems, index = [];
    var n = items.isNil() ? 0 : items.count;
    for (var i = 0; i < n; i++) {
      var item = items.objectAtIndex(i), types = item.types, entry = [];
      for (var j = 0; j < types.count; j++) {
        var type = ObjC.unwrap(types.objectAtIndex(j));
        var data = item.dataForType(type);
        if (data.isNil()) continue;
        var name = i + "_" + j + ".bin";
        data.writeToFileAtomically($(dir + "/" + name), true);
        entry.push({type: type, file: name});
      }
      index.push(entry);
    }
    $(JSON.stringify(index)).writeToFileAtomicallyEncodingError($(dir + "/index.json"), true, $.NSUTF8StringEncoding, null);
    return String(pb.changeCount);
  }
  if (cmd === "restore") {
    var dir = argv[1];
    var raw = $.NSString.stringWithContentsOfFileEncodingError($(dir + "/index.json"), $.NSUTF8StringEncoding, null);
    if (raw.isNil()) return "missing";
    var index = JSON.parse(ObjC.unwrap(raw)), objects = [];
    for (var i = 0; i < index.length; i++) {
      var item = $.NSPasteboardItem.alloc.init;
      for (var j = 0; j < index[i].length; j++) {
        var data = $.NSData.dataWithContentsOfFile($(dir + "/" + index[i][j].file));
        if (!data.isNil()) item.setDataForType(data, $(index[i][j].type));
      }
      objects.push(item);
    }
    pb.clearContents;
    if (objects.length) pb.writeObjects($(objects));
    return String(pb.changeCount);
  }
  if (cmd === "image") {
    var image = $.NSImage.alloc.initWithContentsOfFile($(argv[1]));
    if (image.isNil()) throw new Error("cannot read image " + argv[1]);
    pb.clearContents;
    var data = $.NSData.dataWithContentsOfFile($(argv[1]));
    var item = $.NSPasteboardItem.alloc.init;
    var lower = argv[1].toLowerCase();
    if (lower.endsWith(".png")) item.setDataForType(data, $("public.png"));
    else if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) item.setDataForType(data, $("public.jpeg"));
    item.setDataForType(image.TIFFRepresentation, $("public.tiff"));
    pb.writeObjects($([item]));
    return String(pb.changeCount);
  }
  if (cmd === "text") {
    var text = $.NSString.stringWithContentsOfFileEncodingError($(argv[1]), $.NSUTF8StringEncoding, null);
    pb.clearContents;
    pb.setStringForType(text, $("public.utf8-plain-text"));
    return String(pb.changeCount);
  }
  throw new Error("unknown command " + cmd);
}
