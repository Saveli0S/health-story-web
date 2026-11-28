'use strict';

const consultationSourceNames={
  visit:'Визиты',lab:'Бланки анализов',file:'Вложения',exam:'Обследования',
  episode:'Эпизоды',indicator:'Динамика показателей',prevent:'Профилактика',profile:'Медкарта'
};

function consultationFiles(){return allFiles().filter(f=>f.category!=='Лаборатория')}
function consultationFileText(file){
  return [...new Set([file.clinicalText,...(file.checked===true?[file.context,file.recommendation]:[])]
    .filter(text=>typeof text==='string').map(text=>text.trim()).filter(Boolean))];
}
function consultationFileExams(id){return current().exams.filter(e=>e.attachments.some(a=>a.id===id))}

function consultSources(){
  const item=(kind,id,label,details,tags=[],date='',keywords='')=>({
    key:id?kind+':'+id:kind,kind,label,details,tags,
    selection:date?label+' · '+preventionDate(date):label,
    search:tagWords([label,details,keywords,date,...tags.map(t=>t.name)].join(' '))
  });
  const combined=lists=>[...new Map(lists.flat().map(t=>[t.id,t])).values()];
  const reports=labs().map(file=>({file,report:reportInfo(file)}));
  return [
    ...person.visits.map(v=>{
      return item('visit',v[0],v[2],[preventionDate(v[1]),doctorLabel(v[3]),visitClinic(v)].filter(Boolean).join(' · '),recordTags('visit',v[0]),v[1],v[4]);
    }),
    ...reports.map(({file,report})=>{
      const date=report.date||report.documentDate||'';
      return item('lab',file.id,report.name,[preventionDate(date),report.laboratory,report.category,'Показателей: '+report.rows.length].filter(Boolean).join(' · '),
        recordTags('lab',file.id),date,[file.name,...report.rows.map(row=>row.name)].join(' '));
    }),
    ...consultationFiles().map(f=>{
      const content=consultationFileText(f).length?'Сверенный текст':consultationFileExams(f.id).length?'Данные обследования':'Только вид и дата';
      return item('file',f.id,f.name,[preventionDate(f.date),f.category,content].filter(Boolean).join(' · '),recordTags('file',f.id),f.date);
    }),
    ...current().exams.map(e=>item('exam',e.id,examTitle(e),[preventionDate(e.date),...e.parameters.map(p=>p.name)].join(' · '),recordTags('exam',e.id),e.date)),
    ...current().episodes.map(e=>{
      const visits=episodeVisits(e.id),ids=new Set(visits.map(v=>v[0]));
      const tags=combined([...visits.map(v=>recordTags('visit',v[0])),...reports.filter(({file})=>ids.has(file.visit)).map(({file})=>recordTags('lab',file.id))]);
      return item('episode',e.id,e.name,'Все визиты и связанные бланки',tags);
    }),
    ...indicatorGroups().map(g=>item('indicator',g.key,g.name+' · '+seriesDescription(g),[...new Set(g.points.map(p=>p.raw.name))].join(', '),combined(g.points.map(p=>recordTags('lab',p.source))))),
    ...current().prevention.map(p=>item('prevent',p.id,p.title,preventionKinds[p.kind]+' · '+scheduleLabel(p),recordTags('prevent',p.id))),
    item('profile','','Медкарта','Возраст, рост, вес, аллергии, хронические заболевания и текущие препараты')
  ];
}

function consultationSelectionKey(key){return key.startsWith('document:')?'file:'+key.slice(9):key}
function consultSelectionSummary(form,selected,sources){
  const rows=sources.filter(source=>selected.has(source.key));
  const summary=form.querySelector('#selected-sources');
  summary.innerHTML=rows.slice(0,3).map(s=>'<button type="button" class="record-tag" data-unselect="'+esc(s.key)+'" aria-label="'+esc('Убрать '+s.selection)+'">'+esc(s.selection)+' ×</button>').join('')+
    (rows.length>3?'<span class="hint">Ещё '+(rows.length-3)+'</span>':'');
  form.querySelector('#consult-source-count').textContent=rows.length?'Выбрано: '+rows.length:'Данные профиля ещё не выбраны.';
}

function openConsultSources(){
  const parent=routes.at(-2)?.consultation;
  if(!parent){goBack();return}
  const sources=consultSources(),selected=new Set(parent.selected);
  const tags=prototypeState.tags;
  openPanel(person.name,'Выбрать данные',
    '<form id="consult-sources-form" class="edit-form consult-source-page">'+
    '<div class="consult-source-filters"><label class="consult-source-query">Поиск по данным<input id="consult-source-search" name="query" type="search" placeholder="Врач, анализ, документ или тег"></label>'+
    '<label>Тип данных<select name="sourceKind"><option value="">Все типы</option>'+Object.entries(consultationSourceNames).map(([id,title])=>'<option value="'+id+'">'+esc(title)+'</option>').join('')+'</select></label>'+
    '<label>Тег<select name="sourceTag"><option value="">Все теги</option>'+tags.map(t=>'<option value="'+esc(t.id)+'">'+esc(t.name)+'</option>').join('')+'</select></label></div>'+
    '<div class="consult-source-results" id="consult-source-results" role="region" aria-label="Подходящие записи" tabindex="0"></div>'+
    '<div class="consult-source-footer"><p class="hint" id="picker-status" role="status"></p><button class="button primary">Готово</button></div></form>');
  const form=document.querySelector('#consult-sources-form'),results=form.querySelector('#consult-source-results');
  const {query,sourceKind,sourceTag}=form.elements;
  const pageSize=36;
  let limit=pageSize,matches=[],showSelected=false;
  const row=s=>'<label class="source-choice picker-source"><input type="checkbox" name="source" value="'+esc(s.key)+'" '+(selected.has(s.key)?'checked':'')+'>'+
    '<span><strong>'+esc(s.label)+'</strong><small>'+esc(s.details)+'</small>'+
    (s.tags.length?'<small class="source-tags">'+s.tags.map(t=>esc(t.name)).join(' · ')+'</small>':'')+'</span></label>';
  function updateStatus(){
    form.querySelector('#picker-status').textContent='Найдено: '+matches.length+' · Выбрано: '+sources.filter(s=>selected.has(s.key)).length;
    const bulk=form.querySelector('[data-source-bulk]');
    if(bulk)bulk.textContent=matches.every(s=>selected.has(s.key))?'Снять выбор с найденных бланков':'Добавить все найденные бланки ('+matches.length+')';
  }
  function renderResults(preserveScroll=false){
    const words=tagWords(query.value).split(' ').filter(Boolean);
    matches=sources.filter(s=>(!showSelected||selected.has(s.key))&&(!sourceKind.value||s.kind===sourceKind.value)&&
      (!sourceTag.value||s.tags.some(t=>t.id===sourceTag.value))&&words.every(word=>s.search.includes(word)));
    const visible=matches.slice(0,limit),position=results.scrollTop;
    results.innerHTML='<div class="actions left consult-source-actions"><button type="button" class="text-button" data-source-selected aria-pressed="'+showSelected+'">'+
      (showSelected?'Показать все записи':'Показать только выбранные')+'</button>'+
      (sourceKind.value==='lab'&&matches.length>1&&!showSelected?'<button type="button" class="inline-action" data-source-bulk></button>':'')+'</div>'+
      (visible.length?Object.entries(consultationSourceNames).map(([kind,title])=>{
        const items=visible.filter(s=>s.kind===kind);
        return items.length?'<section class="consult-source-group"><h3>'+esc(title)+'</h3>'+items.map(row).join('')+'</section>':'';
      }).join(''):'<p class="empty">Подходящих записей нет.</p>')+
      (matches.length>limit?'<button type="button" class="button secondary" data-source-more>Показать ещё</button>':'');
    results.scrollTop=preserveScroll?position:0;
    updateStatus();
  }
  function resetResults(){limit=pageSize;renderResults()}
  query.addEventListener('input',resetResults);
  for(const filter of [sourceKind,sourceTag])filter.addEventListener('change',resetResults);
  results.addEventListener('change',({target})=>{
    if(target.name!=='source')return;
    if(target.checked)selected.add(target.value);else selected.delete(target.value);
    updateStatus();
  });
  results.addEventListener('click',({target})=>{
    const button=target.closest('button');
    if(!button)return;
    if(button.hasAttribute('data-source-more')){
      const next=results.querySelectorAll('[name=source]').length;
      limit+=pageSize;
      renderResults(true);
      results.querySelectorAll('[name=source]')[next]?.focus({preventScroll:true});
    }
    if(button.hasAttribute('data-source-selected')){
      showSelected=!showSelected;
      if(showSelected)for(const filter of [query,sourceKind,sourceTag])filter.value='';
      resetResults();results.querySelector('[data-source-selected]').focus();
    }
    if(button.hasAttribute('data-source-bulk')){
      const remove=matches.every(s=>selected.has(s.key));
      for(const s of matches)if(remove)selected.delete(s.key);else selected.add(s.key);
      renderResults(true);results.querySelector('[data-source-bulk]').focus();
    }
  });
  form.addEventListener('submit',event=>{
    event.preventDefault();
    parent.selected=new Set(sources.filter(s=>selected.has(s.key)).map(s=>s.key));
    goBack();
  });
  renderResults();
}
