import Foundation
import PDFKit
import Vision
import UIKit
import ImageIO
import JavaScriptCore

struct RecognizedDocument {
    var text = ""
    // Vision only supplies line confidence. Never ascribe it to individual digits.
    var uncertainLines: [[String: Any]] = []
    var warnings: [String] = []
}

enum ClinicalOCR {
    static func read(_ data: Data, mime: String, pdfRows: Bool = false, labLayout: JSContext? = nil) throws -> RecognizedDocument {
        if mime.hasPrefix("text/") {
            return RecognizedDocument(text: String(decoding: data, as: UTF8.self))
        }
        let layout = pdfRows ? labLayout ?? makeLabLayout() : nil
        if mime == "application/pdf" || data.starts(with: Data("%PDF".utf8)) {
            guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else {
                throw NSError(domain:"ClinicalOCR",code:1,userInfo:[NSLocalizedDescriptionKey:"Не удалось прочитать PDF. Проверьте исходный файл."])
            }
            var result = RecognizedDocument()
            var pages = [String]()
            for index in 0..<pdf.pageCount {
                let pageNumber = index + 1
                guard let page = pdf.page(at: index) else {
                    result.warnings.append("Не удалось открыть страницу \(pageNumber).")
                    continue
                }
                let extracted = pdfRows ? tableText(on: page, layout:layout) : page.string
                let native = extracted?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.subtracting(.init(charactersIn:"\t"))) ?? ""
                if !native.isEmpty, (pdfRows && native.contains("\t") || !hasRaster(page)) {
                    pages.append(native)
                    continue
                }
                // Text and scanned pages can occur in the same PDF.
                let bounds = page.bounds(for: .mediaBox).size
                let scale = (pdfRows ? 2900.0:2400.0) / max(1, max(bounds.width,bounds.height))
                let size = CGSize(width:bounds.width*scale,height:bounds.height*scale)
                if let image = page.thumbnail(of:size,for:.mediaBox).cgImage,
                   let scan = try? recognize(image, orientation:.up, page:pageNumber, layout:layout), !scan.text.isEmpty {
                    let body=additionalLines(scan.text,native:native)
                    pages.append(pdfRows && scan.text.contains("\t") ? scan.text:[native,body].filter{!$0.isEmpty}.joined(separator:"\n"))
                    result.uncertainLines += scan.uncertainLines; result.warnings += scan.warnings
                } else {
                    if !native.isEmpty {pages.append(native)}
                    result.warnings.append("Графическая часть страницы \(pageNumber) не распознана. Сверьте оригинал и заполните пропуски.")
                }
            }
            result.text = pages.joined(separator:"\n\n")
            return result
        }
        guard let source = CGImageSourceCreateWithData(data as CFData,nil),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil) else {
            throw NSError(domain:"ClinicalOCR",code:2,userInfo:[NSLocalizedDescriptionKey:"Не удалось прочитать изображение."])
        }
        let metadata = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any]
        let orientation = CGImagePropertyOrientation(rawValue:metadata?[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
        return try recognize(image, orientation:orientation, page:1, layout:layout)
    }

    private struct LabGrid: Decodable {
        let xs: [CGFloat], ys: [CGFloat]
    }
    private static func makeLabLayout() -> JSContext? {
        guard let url = Bundle.main.url(forResource:"clinical-parser", withExtension:"js"),
              let script = try? String(contentsOf:url, encoding:.utf8), let js = JSContext() else { return nil }
        js.evaluateScript(script)
        return js.exception == nil ? js : nil
    }
    private static func labGrids(_ image: CGImage, layout: JSContext) -> [LabGrid] {
        let scale = min(1,1150.0/CGFloat(max(image.width,image.height)))
        let width = max(1,Int(CGFloat(image.width)*scale)), height = max(1,Int(CGFloat(image.height)*scale))
        guard let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width,
                                      space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let pixels = context.data else { return [] }
        let bounds = CGRect(x:0,y:0,width:width,height:height)
        context.setFillColor(gray:1,alpha:1); context.fill(bounds); context.draw(image,in:bounds)
        let mask = String(unsafeUninitializedCapacity: width*height) { buffer in
            let input = pixels.assumingMemoryBound(to: UInt8.self)
            for offset in 0..<(width*height) { buffer[offset] = input[offset]<175 ? 49:48 }
            return width*height
        }
        guard let result=layout.objectForKeyedSubscript("labPageGridsFromMask")?.call(withArguments:[width,height,mask])?.toArray(),
              let data=try? JSONSerialization.data(withJSONObject:result) else { return [] }
        return (try? JSONDecoder().decode([LabGrid].self, from:data)) ?? []
    }
    private static func tableText(on page: PDFPage, layout: JSContext?) -> String? {
        // PDFKit can return result and unit columns in separate blocks.
        let selections = page.selection(for: page.bounds(for: .cropBox))?.selectionsByLine() ?? []
        let cells = selections.compactMap { line -> (text: String, bounds: CGRect)? in
            guard let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            let bounds = line.bounds(for: page)
            return bounds.isEmpty ? nil : (text, bounds)
        }.sorted { $0.bounds.midY > $1.bounds.midY }
        if cells.isEmpty { return page.string }
        let paper = page.bounds(for:.mediaBox)
        var ruled=[(top:CGFloat,bottom:CGFloat,lines:[String])]()
        var foundGrid=false
        if let layout, page.rotation == 0 {
            let scale=1150/max(paper.width,paper.height)
            if let image=page.thumbnail(of:CGSize(width:paper.width*scale,height:paper.height*scale),for:.mediaBox).cgImage {
                for grid in labGrids(image,layout:layout) {
                    foundGrid=true
                    let matrix=zip(grid.ys,grid.ys.dropFirst()).map { top,bottom in
                        zip(grid.xs,grid.xs.dropFirst()).map { left,right in
                            let cell=CGRect(x:paper.minX+left*paper.width,y:paper.maxY-bottom*paper.height,
                                            width:(right-left)*paper.width,height:(bottom-top)*paper.height)
                            return page.selection(for:cell.insetBy(dx:0.8,dy:0.8))?.string ?? ""
                        }
                    }
                    if let lines=layout.objectForKeyedSubscript("labGridLines")?.call(withArguments:[matrix])?.toArray() as? [String], !lines.isEmpty {
                        ruled.append((paper.maxY-grid.ys[0]*paper.height,paper.maxY-grid.ys[grid.ys.count-1]*paper.height,lines))
                    }
                }
            }
        }
        var rows = [[(text: String, bounds: CGRect)]]()
        for cell in cells {
            if ruled.contains(where:{cell.bounds.midY <= $0.top && cell.bounds.midY > $0.bottom}) { continue }
            if let first = rows.last?.first,
               first.bounds.midY - cell.bounds.midY <= max(1, min(first.bounds.height, cell.bounds.height) * 0.35) {
                rows[rows.count - 1].append(cell)
            } else {
                rows.append([cell])
            }
        }
        let ordinary=rows.compactMap { row -> (CGFloat,[String])? in
            guard let first=row.first else {return nil}
            return (first.bounds.midY,[row.sorted { $0.bounds.minX < $1.bounds.minX }.map(\.text).joined(separator:" ")])
        }
        let text=(ordinary+ruled.map{($0.top,$0.lines)}).sorted{$0.0>$1.0}.flatMap{$0.1}.joined(separator:"\n")
        return foundGrid && ruled.isEmpty ? markUncertainGrid(text,layout:layout):text
    }

    private static func hasRaster(_ page:PDFPage) -> Bool {
        guard let dict=page.pageRef?.dictionary else {return true}
        var resources:CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dict,"Resources",&resources) else {return true}
        func image(in root:CGPDFDictionaryRef?, depth:Int) -> Bool {
            var objects:CGPDFDictionaryRef?
            guard depth<8, let root, CGPDFDictionaryGetDictionary(root,"XObject",&objects), let objects else {return false}
            var found=false
            CGPDFDictionaryApplyBlock(objects,{_,value,_ in
                var stream:CGPDFStreamRef?
                guard CGPDFObjectGetValue(value,.stream,&stream),let stream,let desc=CGPDFStreamGetDictionary(stream) else {return true}
                var ptr:UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(desc,"Subtype",&ptr),let ptr else {return true}
                if String(cString:ptr)=="Image" {
                    var width=0,height=0
                    CGPDFDictionaryGetInteger(desc,"Width",&width);CGPDFDictionaryGetInteger(desc,"Height",&height)
                    found=max(width,height)>=200
                } else if String(cString:ptr)=="Form" {
                    var next:CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(desc,"Resources",&next) {found=image(in:next,depth:depth+1)}
                }
                return !found
            },nil)
            return found
        }
        return image(in:resources,depth:0)
    }
    private static func additionalLines(_ ocr:String,native:String) -> String {
        if native.isEmpty {return ocr}
        func normalized(_ value:String) -> String {
            value.lowercased().filter{ $0.isLetter || $0.isNumber }
        }
        let original = normalized(native)
        return ocr.split(separator:"\n").map(String.init).filter {
            let candidate=normalized($0)
            return !candidate.isEmpty && !original.contains(candidate)
        }.joined(separator:"\n")
    }
    private static func hideLabGrid(_ image: CGImage, grids: [LabGrid]) -> CGImage? {
        guard !grids.isEmpty,
              let context=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:0,
                                    space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else {return nil}
        let width=CGFloat(image.width),height=CGFloat(image.height)
        context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
        context.setFillColor(gray:1,alpha:1)
        for grid in grids {
            guard let x1=grid.xs.first,let x2=grid.xs.last,let y1=grid.ys.first,let y2=grid.ys.last else {continue}
            let horizontal=height/1150*3,vertical=width/1150*4
            for y in grid.ys {context.fill(CGRect(x:x1*width-vertical,y:(1-y)*height-horizontal,width:(x2-x1)*width+2*vertical,height:2*horizontal))}
            for x in grid.xs {context.fill(CGRect(x:x*width-vertical,y:(1-y2)*height,width:2*vertical,height:(y2-y1)*height))}
        }
        return context.makeImage()
    }
    private static func markUncertainGrid(_ text:String, layout:JSContext?) -> String {
        layout?.objectForKeyedSubscript("markUncertainLabGrid")?.call(withArguments:[text])?.toString() ?? text
    }

    private struct LabWord {
        let x: CGFloat, y: CGFloat, text: String, confidence: Float
        var json:[String:Any] {["x":x,"y":y,"text":text,"confidence":confidence]}
    }
    private static func labWords(_ candidates:[VNRecognizedText], crop:CGRect, size:CGSize) -> [LabWord] {
        candidates.flatMap { candidate in
            candidate.string.split(whereSeparator:\.isWhitespace).compactMap { word -> LabWord? in
                guard let bounds=try? candidate.boundingBox(for:word.startIndex..<word.endIndex) else {return nil}
                let box=bounds.boundingBox
                return LabWord(x:(crop.minX+box.midX*crop.width)/size.width,
                               y:(crop.minY+(1-box.midY)*crop.height)/size.height,text:String(word),confidence:candidate.confidence)
            }
        }
    }

    private static func labRangeColumn(_ grid:LabGrid, in image:CGImage, request:VNRecognizeTextRequest) -> [LabWord] {
        guard let right=grid.xs.last,let top=grid.ys.first,let bottom=grid.ys.last else {return []}
        let left=grid.xs[grid.xs.count-2],width=CGFloat(image.width),height=CGFloat(image.height)
        let rect=CGRect(x:left*width,y:top*height,width:(right-left)*width,height:(bottom-top)*height).integral
        guard let cropped=image.cropping(to:rect),
              (try? VNImageRequestHandler(cgImage:cropped,orientation:.up).perform([request])) != nil else {return []}
        return labWords((request.results ?? []).compactMap{$0.topCandidates(1).first},crop:rect,size:CGSize(width:width,height:height))
    }

    private static func recognize(_ image: CGImage, orientation: CGImagePropertyOrientation, page: Int, layout: JSContext?) throws -> RecognizedDocument {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        let supported = try request.supportedRecognitionLanguages()
        let languages = ["ru-RU", "en-US"].filter(supported.contains)
        if !languages.isEmpty {request.recognitionLanguages = languages}
        let grids=orientation == .up ? layout.map{labGrids(image,layout:$0)} ?? []:[]
        let source=hideLabGrid(image,grids:grids) ?? image
        try VNImageRequestHandler(cgImage:source,orientation:orientation).perform([request])
        let observations = (request.results ?? []).compactMap { observation -> (CGRect,VNRecognizedText)? in
            guard let text = observation.topCandidates(1).first else { return nil }
            return (observation.boundingBox, text)
        }.sorted { $0.0.midY > $1.0.midY }
        // Rejoin columns at the same baseline before passing the rows to the table parser.
        var lines = [[(CGRect,VNRecognizedText)]]()
        for fragment in observations {
            if let previous = lines.last?.first, abs(fragment.0.midY - previous.0.midY) < min(previous.0.height,fragment.0.height)*0.48 {
                lines[lines.count-1].append(fragment)
            } else { lines.append([fragment]) }
        }
        var result = RecognizedDocument()
        var output = [(y:CGFloat,text:String)]()
        for line in lines {
            let fragments = line.sorted { $0.0.minX < $1.0.minX }
            let text = fragments.map{$0.1.string}.joined(separator:"  ")
            if let first=line.first {output.append((1-first.0.midY,text))}
            if fragments.contains(where:{ $0.1.confidence < 0.75 }) {
                result.uncertainLines.append(["text":text,"page":page])
            }
        }
        var decodedGrid=false
        if let layout {
            if !grids.isEmpty {
                let size=CGSize(width:source.width,height:source.height)
                let words=labWords(observations.map(\.1),crop:CGRect(origin:.zero,size:size),size:size)
                for grid in grids {
                    guard let start=grid.ys.first,let end=grid.ys.last,let right=grid.xs.last else {continue}
                    let left=grid.xs[grid.xs.count-2]
                    let column=labRangeColumn(grid,in:source,request:request)
                    let ranges=column.filter{$0.y>=start && $0.y<end && $0.x>=left && $0.x<right}
                    let old=words.filter{$0.y>=start && $0.y<end && $0.x>=left && $0.x<right}
                    let useColumn=ranges.count>=old.count/2 && !ranges.isEmpty
                    let precise=useColumn ? words.filter{$0.y<start || $0.y>=end || $0.x<left || $0.x>=right}+ranges : words
                    let arguments:[Any]=[precise.map(\.json),["xs":grid.xs,"ys":grid.ys],useColumn ? old.map(\.json):[]]
                    if let text=layout.objectForKeyedSubscript("labPositionedGrid")?.call(withArguments:arguments)?.toArray() as? [String],
                       !text.isEmpty {
                        output.removeAll{$0.y>=start && $0.y<end}
                        output.append((start,text.joined(separator:"\n")))
                        decodedGrid=true
                    }
                }
            }
        }
        result.text = output.sorted{$0.y<$1.y}.map(\.text).joined(separator:"\n")
        if !grids.isEmpty && !decodedGrid && !result.text.isEmpty {
            result.text=markUncertainGrid(result.text,layout:layout)
            result.warnings.append("Границы таблицы распознаны не полностью. Сверьте референсы с оригиналом.")
        }
        if result.text.isEmpty { result.warnings.append("Текст на странице \(page) не распознан. Проверьте оригинал.") }
        if !supported.contains("ru-RU") { result.warnings.append("На устройстве недоступно распознавание русского языка. Проверьте русскоязычные поля.") }
        return result
    }
}
