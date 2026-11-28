'use strict';

// Both engines and language data are served with the app. Recognition accepts local Blobs.
const recognitionRoot=new URL('assets/recognition/',document.baseURI);
let engineScript;
function loadTextEngine(){
  if(!engineScript){
    engineScript=new Promise((resolve,reject)=>{
      const script=document.createElement('script');
      script.src=new URL('tesseract.min.js',recognitionRoot);
      script.onload=resolve;
      script.onerror=()=>{script.remove();engineScript=null;reject(Error('Не удалось загрузить распознаватель.'))};
      document.head.append(script);
    });
  }
  return engineScript;
}
async function openLocalPdf(blob){
  const pdfjs=await import(new URL('pdf.min.mjs',recognitionRoot).href);
  pdfjs.GlobalWorkerOptions.workerSrc=new URL('pdf.worker.min.mjs',recognitionRoot).href;
  return pdfjs.getDocument({data:new Uint8Array(await blob.arrayBuffer()),isEvalSupported:false,useSystemFonts:true}).promise;
}
async function drawPaper(page,longSide){
  const initial=page.getViewport({scale:1});
  const viewport=page.getViewport({scale:longSide/Math.max(initial.width,initial.height)});
  const canvas=document.createElement('canvas');
  canvas.width=Math.ceil(viewport.width);canvas.height=Math.ceil(viewport.height);
  await page.render({canvasContext:canvas.getContext('2d'),viewport}).promise;
  return canvas;
}
function isTextFile(file){return file.type==='text/plain'||/\.txt$/i.test(file.name||'')}
const photoAccept='image/*,.heic,.heif';
function isHeif(file){return /^image\/hei[cf](?:-sequence)?$/i.test(file.type||'')||/\.hei[cf]$/i.test(file.name||'')}
function isPhoto(file){return /^image\//.test(file.type)||/\.(?:png|jpe?g|webp)$/i.test(file.name||'')||isHeif(file)}
function isPdf(file){return file.type==='application/pdf'||/\.pdf$/i.test(file.name||'')}
async function loadBrowserPhoto(blob){
  const url=URL.createObjectURL(blob),image=new Image();
  try{
    image.src=url;await image.decode();return image;
  }finally{URL.revokeObjectURL(url)}
}
let heifDecodeQueue=Promise.resolve();
function loadHeifPhoto(blob,longSide){
  // A full-resolution decode can use substantial memory. Run one at a time off the UI thread.
  const job=heifDecodeQueue.then(()=>new Promise((resolve,reject)=>{
    const worker=new Worker(new URL('heif-worker.js',recognitionRoot),{type:'module'});
    const failed=()=>finish(null);
    const timeout=setTimeout(failed,30000);
    function finish(bitmap){
      clearTimeout(timeout);worker.terminate();
      if(bitmap)resolve(bitmap);
      else reject(Error('Не удалось преобразовать HEIC или HEIF.'));
    }
    worker.onmessage=event=>finish(event.data);
    worker.onerror=failed;
    worker.onmessageerror=failed;
    worker.postMessage({blob,longSide});
  }));
  heifDecodeQueue=job.then(()=>{},()=>{});
  return job;
}
function drawPhoto(image,width,height,longSide){
  const ratio=Math.min(1,longSide/Math.max(width,height));
  const canvas=document.createElement('canvas');
  canvas.width=Math.max(1,Math.round(width*ratio));
  canvas.height=Math.max(1,Math.round(height*ratio));
  const context=canvas.getContext('2d');
  context.fillStyle='#fff';context.fillRect(0,0,canvas.width,canvas.height);
  context.drawImage(image,0,0,canvas.width,canvas.height);
  return canvas;
}
async function openPhoto(blob,metadata=blob,longSide=2600){
  try{return await loadBrowserPhoto(blob)}
  catch(error){
    if(!isHeif(metadata)&&!isHeif(blob))throw error;
    const bitmap=await loadHeifPhoto(blob,longSide);
    try{return drawPhoto(bitmap,bitmap.width,bitmap.height,longSide)}
    finally{bitmap.close()}
  }
}
async function photoCanvas(blob,longSide=2600,metadata=blob){
  const photo=await openPhoto(blob,metadata,longSide);
  return photo instanceof HTMLCanvasElement?photo:drawPhoto(photo,photo.naturalWidth,photo.naturalHeight,longSide);
}
// Tesseract TSV gives word confidence for raster pages. Keep questionable lines local for review.
function uncertainLines(tsv,page){
  const lines=new Map();
  for(const row of (tsv||'').split('\n')){
    const [level,,block,paragraph,line,,,,,,confidence,...parts]=row.split('\t');
    const word=parts.join(' ').trim();if(level!=='5'||!word)continue;
    const key=[block,paragraph,line].join('/'),entry=lines.get(key)||{words:[],unclear:false};
    entry.words.push({text:word,confidence:Number(confidence)});
    if(Number(confidence)>=0&&Number(confidence)<65&&/[\p{L}\d]/u.test(word))entry.unclear=true;
    lines.set(key,entry);
  }
  return [...lines.values()].filter(l=>l.unclear).map(l=>({page,text:l.words.map(w=>w.text).join(' '),words:l.words.filter(w=>w.confidence>=0&&w.confidence<65)}));
}
function pdfTableText(items,viewport,grids=[]){
  // A PDF can store one whole column before the next one. Match cells by baseline.
  const cells=items.filter(item=>typeof item.str==='string'&&item.str.trim()).map(item=>{
    const [x,y]=viewport.convertToViewportPoint(item.transform[4],item.transform[5]);
    return {x,y,text:item.str.trim(),height:item.height,width:item.width};
  }).sort((a,b)=>a.y-b.y||a.x-b.x);
  const normalized=grids.length?cells.map(cell=>({x:(cell.x+Math.min(cell.height,cell.width||0)*.3)/viewport.width,
    y:(cell.y-cell.height*.27)/viewport.height,text:cell.text})):[];
  return labTextWithGrid(normalized,grids,cells,viewport.height);
}
function labTextWithGrid(positioned,grids,cells,height){
  const ruled=grids.flatMap(grid=>{
    const lines=labPositionedGrid(positioned,grid);
    return lines?[{start:grid.ys[0],end:grid.ys.at(-1),lines}]:[];
  });
  const rows=[];
  for(const cell of cells){
    const center=(cell.y-cell.height*.27)/height;
    if(ruled.some(grid=>center>=grid.start&&center<grid.end))continue;
    const row=rows.at(-1);
    if(row&&cell.y-row.y<=Math.max(1,Math.min(row.height,cell.height)*.3))row.cells.push(cell);
    else rows.push({y:cell.y,height:cell.height,cells:[cell]});
  }
  const text=[...rows.map(row=>({start:row.y/height||0,lines:[row.cells.sort((a,b)=>a.x-b.x).map(cell=>cell.text).join(' ')]})),...ruled]
    .sort((a,b)=>a.start-b.start).flatMap(row=>row.lines).join('\n');
  return grids.length&&!ruled.length?markUncertainLabGrid(text):text;
}
function labCanvasGrids(canvas){
  const {width,height}=canvas;
  const pixels=canvas.getContext('2d').getImageData(0,0,width,height).data;
  return labPageGrids(width,height,at=>pixels[at*4]<175);
}
function pdfDocumentText(items){
  const lines=[];
  let line='',lastY=null;
  for(const item of items){
    if(typeof item.str!=='string')continue;
    const y=item.transform[5];
    if(line&&lastY!==null&&Math.abs(y-lastY)>Math.max(3,item.height*.5)){lines.push(line.trim());line=''}
    line+=item.str+' ';lastY=y;
    if(item.hasEOL){lines.push(line.trim());line=''}
  }
  if(line.trim())lines.push(line.trim());
  return lines.filter(Boolean).join('\n');
}
function removeTableRules(canvas){
  const {width,height}=canvas,context=canvas.getContext('2d');
  const image=context.getImageData(0,0,width,height),pixels=image.data;
  const bands=[];
  for(let y=0;y<height;y++){
    const strokes=[];
    let start=0;
    for(let x=0;x<=width;x++){
      if(x<width&&pixels[(y*width+x)*4]<210)continue;
      if(x-start>=width*.085)strokes.push([y,start,x]);
      start=x+1;
    }
    if(!strokes.length)continue;
    const band=bands.at(-1);
    if(band?.end===y-1){band.end=y;band.strokes.push(...strokes)}
    else bands.push({start:y,end:y,strokes});
  }
  // Remove separators and thin boxes only when the image has ruled rows.
  const thin=bands.filter(b=>b.end-b.start<Math.max(4,height*.006));
  if(thin.filter(b=>b.strokes.some(([,a,z])=>z-a>=width*.5)).length<3)return false;
  const horizontal=thin.flatMap(b=>b.strokes),boxColumns=new Set();
  const tolerance=Math.ceil(width*.004);
  for(const [,a,b] of horizontal.filter(([,a,b])=>b-a<width*.5)){
    for(const edge of [a,b-1])for(let x=Math.max(0,edge-tolerance);x<Math.min(width,edge+tolerance+1);x++)boxColumns.add(x);
  }
  for(const x of boxColumns){
    let start=0;
    for(let y=0;y<=height;y++){
      if(y<height&&pixels[(y*width+x)*4]<200)continue;
      if(y-start>=Math.max(34,height*.027)){
        for(let at=start;at<y;at++)pixels.fill(255,(at*width+x)*4,(at*width+x)*4+3);
      }
      start=y+1;
    }
  }
  for(const [y,a,b] of horizontal)pixels.fill(255,(y*width+a)*4,(y*width+b)*4);
  context.putImageData(image,0,0);
  return true;
}
async function recognizeDocument(blob,pdf,progress,issues=[],{pdfRows=false}={}){
  if(isTextFile(blob))return (await blob.text()).trim();
  let worker,documentPdf,stage='',pageNumber=1;
  async function readImage(image){
    if(!worker){
      await loadTextEngine();
      worker=await Tesseract.createWorker('rus+eng',1,{
        workerPath:new URL('worker.min.js',recognitionRoot).href,workerBlobURL:false,
        corePath:new URL('tesseract-core-lstm.wasm.js',recognitionRoot).href,
        langPath:recognitionRoot.href,
        logger:msg=>{if(msg.status==='recognizing text')progress(stage+'Распознавание '+Math.round(msg.progress*100)+' %')},
        errorHandler:()=>{}
      });
    }
    const grids=pdfRows?labCanvasGrids(image):[];
    const ruled=pdfRows&&removeTableRules(image);
    const {data}=await worker.recognize(image,{preserve_interword_spaces:ruled?'1':'0'},{text:true,tsv:true});
    issues.push(...uncertainLines(data.tsv,pageNumber));
    if(grids.length){
      const cells=data.tsv.split('\n').flatMap(line=>{
        const [level,,,,,,left,top,width,height,confidence,...words]=line.split('\t');
        const text=words.join(' ').trim();
        return level==='5'&&text?[{x:+left,y:+top+Number(height)*.77,height:+height,width:+width,confidence:Number(confidence)/100,text}]:[];
      }).sort((a,b)=>a.y-b.y||a.x-b.x);
      const positioned=cells.map(cell=>({x:(cell.x+cell.width*.5)/image.width,y:(cell.y-cell.height*.27)/image.height,text:cell.text,confidence:cell.confidence}));
      if(grids.some(grid=>labPositionedGrid(positioned,grid)))return labTextWithGrid(positioned,grids,cells,image.height);
      return markUncertainLabGrid(data.text.trim());
    }
    return data.text.trim();
  }
  try{
    progress('Чтение документа…');
    if(!pdf){
      const canvas=await photoCanvas(blob);
      try{return await readImage(canvas)}finally{canvas.width=canvas.height=1}
    }
    documentPdf=await openLocalPdf(blob);
    const pages=[];
    for(let n=1;n<=documentPdf.numPages;n++){
      pageNumber=n;stage='Страница '+n+' из '+documentPdf.numPages+' · ';progress(stage+'Чтение текста…');
      const page=await documentPdf.getPage(n), content=await page.getTextContent();
      let grids=[];
      if(pdfRows&&content.items.length){
        const canvas=await drawPaper(page,1150);
        try{grids=labCanvasGrids(canvas);}finally{canvas.width=canvas.height=1;}
      }
      let result=pdfRows?pdfTableText(content.items,page.getViewport({scale:1}),grids):pdfDocumentText(content.items);
      const hasText=(result.match(/[\p{L}\p{N}]/gu)||[]).length>=10;
      // Some scans have a small selectable header/footer over a full-page raster.
      let scan=!hasText;
      if(hasText && result.length<350){
        const {OPS}=await import(new URL('pdf.min.mjs',recognitionRoot).href);
        const ops=await page.getOperatorList();
        scan=ops.fnArray.some((op,i)=>[OPS.paintImageXObject,OPS.paintInlineImageXObject].includes(op)&&
          ((ops.argsArray[i][1]||ops.argsArray[i][0]?.width||0)>600));
      }
      if(scan){
        const canvas=await drawPaper(page,2100);
        try{const imageText=await readImage(canvas);if(imageText)result=imageText}finally{canvas.width=canvas.height=1}
      }
      pages.push(result);page.cleanup();
    }
    return pages.join('\n\n');
  }finally{if(worker)await worker.terminate();if(documentPdf)await documentPdf.destroy()}
}
