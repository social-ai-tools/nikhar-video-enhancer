import CoreML
// compiles .mlpackage -> .mlmodelc without Xcode
let dir=URL(fileURLWithPath:CommandLine.arguments[1]), out=URL(fileURLWithPath:CommandLine.arguments[2])
for f in try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil) where f.pathExtension=="mlpackage" {
  let c=try await MLModel.compileModel(at:f); let d=out.appendingPathComponent(f.deletingPathExtension().lastPathComponent+".mlmodelc")
  try? FileManager.default.removeItem(at:d); try FileManager.default.moveItem(at:c,to:d); print(d.lastPathComponent)
}
