import Foundation

enum VisitDrafts {
    static func group(in profile:JournalObject,id:String) -> [JournalObject] {
        let list=entries(profile,"visitDrafts")
        guard let main=list.first(where:{caption($0,"id")==id && caption($0,"parent").isEmpty}) else{return []}
        return [main]+list.filter{caption($0,"parent")==id}
    }
    static func check(_ profile:JournalObject,id:String,expected:[JournalObject]) throws {
        guard NSArray(array:group(in:profile,id:id)).isEqual(to:expected) else {
            throw JournalError("Черновик был изменён на другом устройстве. Откройте его заново.")
        }
    }
    static func fields(_ draft:NativeVisitDraft) -> JournalObject {
        ["episode":draft.episodeID ?? "new","episodeName":draft.episode,"title":draft.title,"date":dayString(draft.date),
         "doctor":draft.doctorSelection,"doctorName":draft.doctor,"specialty":draft.specialty,"clinic":draft.clinic,"note":draft.note,"recommendation":draft.recommendation]
    }
    static func medicines(_ draft:NativeVisitDraft) -> [JournalObject] {
        draft.medicines.map { medicine in
            ["id":medicine.id,"name":medicine.name,"strength":medicine.strength,"form":medicine.form,
             "instructions":medicine.instructions,"documentPrescription":medicine.documentPrescription]
        }
    }

    static func documents(_ draft:NativeVisitDraft, previous:[JournalObject], manualID:String=UUID().uuidString) -> [JournalObject] {
        guard let root=draft.files.first?.id else{
            return [["id":previous.first.map{caption($0,"id")} ?? manualID,
                     "manualOnly":true,"state":"manual","type":"text/plain","date":dayString(),
                     "name":draft.title.trim.isEmpty ? "Черновик визита" : draft.title.trim,
                     "episode":draft.episodeID ?? "","fields":fields(draft),
                     "manualMeds":medicines(draft),"recognizedDate":draft.recognizedDate]]
        }
        return draft.files.map { file in
            var row=previous.first{caption($0,"id")==file.id} ?? [:]
            row.removeValue(forKey:"manualOnly")
            row["id"]=file.id;row["name"]=file.name;row["type"]=file.mime;row["kind"]=file.category
            row["size"]=file.bytes.count;row["date"]=row["date"] ?? dayString()
            row["episode"]=draft.episodeID ?? "";row["parent"]=file.id==root ? nil:root
            row["raw"]=file.raw;row["issues"]=file.issues;row["warnings"]=file.warnings
            row["transcription"]=file.transcription
            row["readCategory"]=file.readCategory;row["readError"]=file.warnings.joined(separator:"\n")
            row["prescriptions"]=file.prescriptions
            row["prescriptionReview"]=file.prescriptionReview
            row["state"]=file.readCategory != nil ? "read" : row["state"] ?? "queued"
            if let lab=file.lab {row["labDraft"]=lab.json}
            if file.id==root {
                row["fields"]=fields(draft);row["manualMeds"]=medicines(draft);row["recognizedDate"]=draft.recognizedDate
                row["position"]=draft.sourcePosition.json
            }
            return row
        }
    }
    static func restore(_ rows:[JournalObject],profile:JournalObject,originals:[String:Data]) throws -> NativeVisitDraft {
        guard let main=rows.first else {throw JournalError("Черновик уже обработан.")}
        let mainHeader=(rows.first{!caption($0["header"] as? JournalObject ?? [:],"title").isEmpty} ?? main)["header"] as? JournalObject ?? [:]
        let fields=mainHeader.merging(main["fields"] as? JournalObject ?? [:]){_,new in new}
        var draft=NativeVisitDraft()
        draft.sourcePosition=NativeSourcePosition(main["position"] as? JournalObject ?? [:])
        draft.title=caption(fields,"title");draft.note=caption(fields,"note");draft.clinic=caption(fields,"clinic")
        draft.doctor=caption(fields,"doctorName");draft.specialty=caption(fields,"specialty");draft.recommendation=caption(fields,"recommendation")
        let selected=fields["doctor"] as? String ?? "new"
        draft.doctorSelection=selected
        if !selected.isEmpty,selected != "new",let values=entries(profile,"addedDoctors").first(where:{caption($0,"id")==selected})?["values"] as? [String],values.count>1 {
            draft.doctor=values[0];draft.specialty=values[1]
            if draft.clinic.isEmpty && values.count>2 {draft.clinic=values[2]}
        }
        let episode=fields["episode"] as? String ?? caption(main,"episode")
        draft.episodeID=episode.isEmpty || episode=="new" ? nil:episode
        draft.episode=entries(profile,"episodes").first{caption($0,"id")==draft.episodeID}?["name"] as? String ?? caption(fields,"episodeName")
        let fmt=DateFormatter();fmt.locale=Locale(identifier:"en_US_POSIX");fmt.dateFormat="yyyy-MM-dd";fmt.isLenient=false
        if let date=fmt.date(from:caption(fields,"date")){draft.date=date;draft.recognizedDate=main["recognizedDate"] as? Bool ?? true}
        draft.medicines=entries(main,"manualMeds").map{NativeMedicine.from($0)}
        for row in rows where row["manualOnly"] as? Bool != true {
            let id=caption(row,"id")
            guard let bytes=originals[id] else {throw JournalError("Для продолжения загрузите оригиналы черновика.")}
            var file=NativeUpload(id:id,category:row["kind"] as? String ?? "Назначения",name:caption(row,"name"),mime:caption(row,"type"),bytes:bytes)
            file.raw=caption(row,"raw");file.transcription=row["transcription"] as? String;file.issues=entries(row,"issues")
            file.prescriptions=entries(row,"prescriptions");file.prescriptionReview=row["prescriptionReview"] as? [JournalObject]
            file.warnings=row["warnings"] as? [String] ?? [caption(row,"readError")].filter{!$0.isEmpty}
            file.readCategory=row["readCategory"] as? String ?? (caption(row,"state")=="read" ? file.category:nil)
            if let lab=row["labDraft"] as? JournalObject{file.lab=LabResult.from(lab)}
            else if file.category=="Лаборатория",!file.raw.isEmpty{file.lab=try ClinicalImport().parseLab(text:file.raw,name:file.name,issues:file.issues)}
            if row["prescriptions"]==nil,file.readCategory != nil,["Назначения","Рекомендации","Заключения","Другое"].contains(file.category) {
                let result=try ClinicalImport().prescriptions(text:file.transcription ?? file.raw,issues:file.issues,category:file.category)
                file.prescriptions=result.ready;file.prescriptionReview=result.pending
                draft.medicines += NativeTreatments.unique(result.ready,existing:draft.medicines.map(\.fields)).map{NativeMedicine.from($0,imported:true)}
            }
            draft.files.append(file)
        }
        return draft
    }
}
