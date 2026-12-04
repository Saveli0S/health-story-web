import SwiftUI
import JavaScriptCore
import UniformTypeIdentifiers

struct ParsedLabRow:Identifiable, Equatable {
    var id=UUID(), name="",value="",unit="",range="",specimen=""
    var json:JournalObject {["name":name.trim,"value":value.trim,"unit":unit.trim,"range":range.trim,"specimen":specimen.trim]}
    func field(_ name:String) -> String {"lab-\(id)-\(name)"}
    var validationIssues:[JournalFieldIssue] {
        let numeric=value.range(of:"^[<>≤≥+−-]?\\s*\\d",options:.regularExpression) != nil
        return [
            ("name",name,"название показателя","Укажите название показателя."),
            ("value",value,"результат","Укажите результат."),
            ("unit",unit,"единицу измерения",numeric ? "Укажите единицу измерения." : ""),
            ("range",range,"референсный диапазон","")
        ].compactMap { key,input,label,required in
            if input.range(of:"[?？�]|неразборчив|уточнить",options:[.regularExpression,.caseInsensitive]) != nil {
                return JournalFieldIssue(field:field(key),message:"Уточните \(label) по оригиналу.")
            }
            return required.isEmpty ? nil : .required(field(key),input,required)
        }
    }
}
struct LabResult:Equatable {
    var name="",date="",laboratory="",category="Другое",rows:[ParsedLabRow]=[]
    var documentDate=""
    var json:JournalObject {
        var result:JournalObject=["name":name.trim,"date":date,"laboratory":laboratory.trim,"category":category,"rows":rows.map(\.json)]
        if !documentDate.isEmpty {result["documentDate"]=documentDate}
        return result
    }
    static func from(_ data:JournalObject) -> LabResult {
        var result=LabResult()
        result.name=caption(data,"name")
        result.date=data["dateEstimated"] as? Bool == true ? "":caption(data,"date")
        result.documentDate=caption(data,"documentDate")
        result.laboratory=caption(data,"laboratory")
        result.category=data["category"] as? String ?? "Другое"
        result.rows=entries(data,"rows").map { r in
            ParsedLabRow(name:caption(r,"name"),value:caption(r,"value"),unit:caption(r,"unit"),range:caption(r,"range"),specimen:caption(r,"specimen"))
        }
        return result
    }
    var validationIssues:[JournalFieldIssue] {
        [
            .required("lab-name",name,"Укажите название исследования."),
            !date.isEmpty && (CoursePeriod.date(date)==nil || date>dayString()) ?
                JournalFieldIssue(field:"lab-date",message:"Укажите дату взятия образца не позже сегодняшнего дня.") : nil,
            rows.isEmpty ? JournalFieldIssue(field:"lab-add-row",message:"Добавьте показатель и его результат.") : nil
        ].compactMap{$0}+rows.flatMap(\.validationIssues)
    }
    var verified:Bool {validationIssues.isEmpty}
}
struct ClinicalImport {
    let js:JSContext
    init(bundle:Bundle = .main) throws {
        guard let ctx=JSContext() else {throw JournalError("Не удалось начать обработку документов.")}
        js=ctx;ctx.evaluateScript("let uid=()=>String(Math.random());let todayLocal=()=>new Date().toLocaleDateString('sv-SE')")
        for resource in ["clinical-parser","privacy"] {
            guard let url=bundle.url(forResource:resource,withExtension:"js") else {throw JournalError("Отсутствует модуль "+resource)}
            ctx.evaluateScript(try String(contentsOf:url,encoding:.utf8))
            if ctx.exception != nil {throw JournalError("Не удалось загрузить модуль "+resource)}
        }
    }
    func redact(_ text:String,names:[String]) throws -> String {
        guard let method=js.objectForKeyedSubscript("anonymizeClinicalText"),!method.isUndefined,
              let result=method.call(withArguments:[text,names]),!result.isUndefined,let clean=result.toString(),js.exception==nil
        else {throw JournalError("Не удалось обезличить данные.")}
        return clean
    }
    func redact(_ text:String,names:[String],clinics:[String],files:[String]) throws -> String {
        guard let method=js.objectForKeyedSubscript("redactClinicalLabels"),!method.isUndefined,
              let value=method.call(withArguments:[text,clinics,files]),!value.isUndefined,
              let masked=value.toString(),js.exception==nil else {
            throw JournalError("Не удалось обезличить данные.")
        }
        return try redact(masked,names:names)
    }
    func seriesPoint(_ row:JournalObject, title:String) -> JournalObject? {
        guard let fn=js.objectForKeyedSubscript("labSeriesPoint"), !fn.isUndefined else {return nil}
        return fn.call(withArguments:[row,title])?.toDictionary() as? JournalObject
    }
    func parseLab(text:String,name:String,issues:[JournalObject]) -> LabResult {
        let info=js.objectForKeyedSubscript("parseLabText")?.call(withArguments:[text,name,issues])?.toDictionary() as? JournalObject ?? [:]
        return LabResult.from(info)
    }
    func prescriptions(text:String, issues:[JournalObject], category:String) -> (ready:[JournalObject], pending:[JournalObject]?) {
        let result=js.objectForKeyedSubscript("prescriptionImport")?.call(withArguments:[text,issues,category=="Назначения"])?.toDictionary() as? JournalObject ?? [:]
        return (entries(result,"ready"),result["needsReview"] as? Bool == true ? entries(result,"pending") : nil)
    }
    func apply(text:String,issues:[[String:Any]]=[],upload:inout NativeUpload,draft:inout NativeVisitDraft) {
        upload.raw=text
        if upload.category=="Назначения" {
            let header=js.objectForKeyedSubscript("parseVisitHeader")?.call(withArguments:[text])?.toDictionary() as? JournalObject ?? [:]
            if draft.title.isEmpty {draft.title=caption(header,"title")}
            if draft.episode.isEmpty {draft.episode=caption(header,"episodeName")}
            if draft.doctor.isEmpty {draft.doctor=caption(header,"doctorName")}
            if draft.specialty.isEmpty {draft.specialty=caption(header,"specialty")}
            if draft.clinic.isEmpty {draft.clinic=caption(header,"clinic")}
            if draft.note.isEmpty {draft.note=caption(header,"note")}
            let fmt=DateFormatter();fmt.locale=Locale(identifier:"en_US_POSIX");fmt.dateFormat="yyyy-MM-dd"
            if let d=fmt.date(from:caption(header,"date")) {if !draft.recognizedDate {draft.date=d;draft.recognizedDate=true}}
        }
        if upload.category=="Лаборатория" {
            upload.lab=parseLab(text:text,name:upload.name,issues:issues)
        } else if ["Назначения","Рекомендации","Заключения","Другое"].contains(upload.category) {
            let textRec=js.objectForKeyedSubscript("recommendationText")?.call(withArguments:[text])?.toString() ?? ""
            if ["Назначения","Рекомендации"].contains(upload.category),!textRec.trim.isEmpty {draft.recommendation = [draft.recommendation,textRec].filter{!$0.isEmpty}.joined(separator:"\n");upload.hasRecommendation=true}
            let result=prescriptions(text:text,issues:issues,category:upload.category)
            upload.prescriptions=result.ready
            upload.prescriptionReview=result.pending
            draft.medicines += NativeTreatments.unique(result.ready,existing:draft.medicines.map(\.fields)).map{NativeMedicine.from($0,imported:true)}
        }
    }
}
struct LabFields:View {
    @Binding var lab:LabResult
    var issues:[JournalFieldIssue]=[]
    var body:some View {
        Group {
            Section("Сведения из бланка"){
                TextField("Название",text:$lab.name).journalField("lab-name",issues)
                JournalCalendarField(title:"Дата взятия образца",day:$lab.date,emptyLabel:"Неизвестна").journalField("lab-date",issues)
                TextField("Лаборатория",text:$lab.laboratory)
                Picker("Категория",selection:$lab.category){ForEach(Array(Set(["Другое","Гематология","Биохимия",lab.category])).sorted(),id:\.self){Text($0).tag($0)}}
            }
            Section("Показатели"){
                ForEach($lab.rows){$r in VStack(alignment:.leading){
                    TextField("Показатель",text:$r.name).journalField(r.field("name"),issues)
                    LabReadingField(value:$r.value).journalField(r.field("value"),issues)
                    TextField("Единица",text:$r.unit).journalField(r.field("unit"),issues)
                    TextField("Референсный диапазон",text:$r.range).journalField(r.field("range"),issues)
                    TextField("Биоматериал",text:$r.specimen)
                }}
                .onDelete{lab.rows.remove(atOffsets:$0)}
                Button("Добавить показатель"){lab.rows.append(ParsedLabRow())}.journalField("lab-add-row",issues)
            }
        }
    }
}
private struct LabReadingField: View {
    @Binding var value: String
    @State private var inputKind: Kind?
    private enum Kind: String, CaseIterable {
        case number="Число", quality="Качественный", other="Порог или текст"
    }
    private let options=["Не обнаружено","Обнаружено","Отрицательно","Положительно","Следы"]
    private var kind: Kind {
        if let inputKind {return inputKind}
        if options.contains(where:{$0.caseInsensitiveCompare(value) == .orderedSame}) {return .quality}
        return value.trim.isEmpty || Double(value.trim.replacingOccurrences(of:",",with:".")) != nil ? .number:.other
    }
    var body: some View {
        Picker("Тип результата",selection:Binding(get:{kind},set:{inputKind=$0})) {
            ForEach(Kind.allCases,id:\.self){Text($0.rawValue).tag($0)}
        }
        TextField("Значение",text:$value).keyboardType(kind == .number ? .decimalPad:.default)
        if kind == .quality {
            Menu("Выбрать результат"){ForEach(options,id:\.self){option in Button(option){value=option}}}
        }
    }
}
struct LabEditor:View {
    @Binding var lab:LabResult
    var body:some View {Form {LabFields(lab:$lab)}.navigationTitle("Сверка бланка")}
}
struct NativeCamera:UIViewControllerRepresentable {
    var receive:(Data)->Void
    @Environment(\.dismiss) var dismiss
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeUIViewController(context:Context)->UIImagePickerController {
        let picker=UIImagePickerController();picker.sourceType = .camera;picker.delegate=context.coordinator;return picker
    }
    func updateUIViewController(_ uiViewController:UIImagePickerController,context:Context){}
    final class Coordinator:NSObject,UIImagePickerControllerDelegate,UINavigationControllerDelegate {
        let parent:NativeCamera
        init(_ parent:NativeCamera){self.parent=parent}
        func imagePickerControllerDidCancel(_ picker:UIImagePickerController){parent.dismiss()}
        func imagePickerController(_ picker:UIImagePickerController,didFinishPickingMediaWithInfo info:[UIImagePickerController.InfoKey:Any]){
            if let img=info[.originalImage] as? UIImage,let bytes=img.jpegData(compressionQuality:0.88){parent.receive(bytes)}
            parent.dismiss()
        }
    }
}
