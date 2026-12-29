function mountStills(root, stage, views, revision, data, viewport) {
  const gallery = element('figure', 'gallery');
  const image = element('img');
  const caption = element('figcaption');
  const controls = element('div', 'still-controls');
  const save = action('Save PNG', () => {
    const a = element('a');
    a.href = image.src;
    a.download = `Smith-${revision.textContent.slice(-8)}-${image.dataset.view}.png`;
    a.click();
  }, 'download');
  const images = element('nav');
  images.setAttribute('aria-label', 'Exported images');
  const back = action('Interactive', () => {
    gallery.remove();
    stage.hidden = views.hidden = false;
    for (const rail of root.querySelectorAll('aside')) rail.hidden = false;
    viewport.draw();
    stage.querySelector('canvas').focus();
  });
  if (viewport) controls.append(back);
  controls.append(images, save);
  gallery.append(image, controls, caption);
  function show(design) {
    revision.textContent = 'Rev ' + design.revision.slice(0, 8);
    revision.title = design.revision;
    const buttons = design.stills.map(({png, renderer, view}, index) => action(human(view), () => {
      image.src = 'data:image/png;base64,' + png;
      image.dataset.view = view;
      image.alt = `${human(view)} · ${design.name} · exported pose`;
      const kind = renderer === 'raytrace' ? 'Ray-traced still' : 'Static preview';
      caption.textContent = `${viewport ? '' : 'WebGL unavailable. '}${kind} · Exported pose`;
      buttons.forEach((b, i) => b.setAttribute('aria-pressed', i === index));
    }));
    images.replaceChildren(...buttons);
    buttons[0].click();
  }
  if (!viewport && data.variants.length > 1) {
    const picker = element('select');
    picker.setAttribute('aria-label', 'Design variant');
    data.variants.forEach((design, i) => picker.add(new Option(design.name, i)));
    picker.onchange = () => show(data.variants[picker.selectedIndex]);
    controls.prepend(picker);
  }
  return design => {
    stage.hidden = views.hidden = true;
    for (const rail of root.querySelectorAll('aside')) rail.hidden = true;
    root.append(gallery);
    show(design);
    if (viewport) back.focus();
  };
}
