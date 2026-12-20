'use strict';

const score = document.getElementById('score');
const status = document.getElementById('status');
const prefix = 'cp-measure-';
const eventSelector = 'g.note[id^="cp-event-"], g.rest[id^="cp-event-"], g.mRest[id^="cp-event-"]';
const svgNamespace = 'http://www.w3.org/2000/svg';
const holdTime = 500;
const movementTolerance = 8;
let toolkit;
let measures = [];
let highlighted = null;
let renderedWidth = 0;
let resizeTimer;
let loaded = false;
let press = null;
let heldSymbol = null;
let suppressClick = false;

const ready = new Promise((resolve, reject) => {
    if (!window.verovio) {
        reject(new Error('The notation renderer could not be loaded.'));
        return;
    }
    const start = () => {
        try { resolve(new verovio.toolkit()); }
        catch (error) { reject(error); }
    };
    if (verovio.module.calledRun) start();
    else verovio.module.onRuntimeInitialized = start;
});

function configurePage() {
    const width = Math.max(1, score.clientWidth);
    const scale = 45;
    const pageWidth = Math.max(700, Math.round((width - 2) * 100 / scale));
    const options = { inputFrom: 'xml', scale, pageWidth, pageHeight: 1450, adjustPageHeight: true,
        pageMarginLeft: 35, pageMarginRight: 35, pageMarginTop: 42, pageMarginBottom: 42,
        header: 'none', footer: 'none', svgViewBox: true, breaks: 'auto' };
    toolkit.setOptions(options);
    return width;
}

function displayPages(width) {
    renderedWidth = width;
    const fragment = document.createDocumentFragment();
    for (let number = 1; number <= toolkit.getPageCount(); number += 1) {
        const page = document.createElement('section');
        page.className = 'page';
        page.innerHTML = toolkit.renderToSVG(number);
        fragment.append(page);
    }
    cancelPress();
    heldSymbol = null;
    score.replaceChildren(fragment);
    for (const element of score.querySelectorAll('g.measure[id]')) {
        const index = parseMeasureID(element.id);
        if (index === null || !measures[index]?.playable) continue;
        const bounds = element.getBBox();
        if (bounds.width <= 0 || bounds.height <= 0) continue;
        const area = document.createElementNS(svgNamespace, 'rect');
        area.setAttribute('class', 'measure-area');
        area.setAttribute('x', bounds.x);
        area.setAttribute('y', bounds.y - 45);
        area.setAttribute('width', bounds.width);
        area.setAttribute('height', bounds.height + 90);
        element.prepend(area);
        element.classList.add('playable');
        area.setAttribute('tabindex', '0');
        area.setAttribute('role', 'button');
        area.setAttribute('aria-label', `Play from measure ${measures[index].number}`);
    }
    for (const event of score.querySelectorAll(eventSelector)) {
        const [, measure] = /^cp-event-(\d+)-(\d+)$/.exec(event.id) ?? [];
        const label = measures[Number(measure)]?.number;
        if (label === undefined) continue;
        event.classList.add('editable-event');
        event.setAttribute('tabindex', '0');
        event.setAttribute('role', 'button');
        const symbol = event.classList.contains('note') ? 'note' : 'rest';
        event.setAttribute('aria-label', `Edit ${symbol} in measure ${label}`);
    }
    updateHighlight(highlighted, true);
}

function parseMeasureID(id) {
    if (!id.startsWith(prefix)) return null;
    const value = id.slice(prefix.length);
    if (!/^\d+$/.test(value)) return null;
    return Number(value);
}

function updateHighlight(index, scroll) {
    highlighted = index;
    const previous = score.querySelector('.measure.current');
    const next = index === null ? null : document.getElementById(`${prefix}${index}`);
    if (previous !== next) {
        previous?.classList.remove('current');
        previous?.removeAttribute('aria-current');
        next?.classList.add('current');
        next?.setAttribute('aria-current', 'true');
    }
    if (scroll) next?.scrollIntoView({block: 'nearest', inline: 'nearest'});
}

function editSymbol(target) {
    const symbol = target.closest(eventSelector);
    if (!symbol) return false;
    const [, measure, ordinal] = /^cp-event-(\d+)-(\d+)$/.exec(symbol.id) ?? [];
    if (measure === undefined) return false;
    window.webkit?.messageHandlers.engravedEvent?.postMessage([Number(measure), Number(ordinal)]);
    return true;
}

function playableMeasure(target) {
    return target.closest('g.measure.playable');
}

function editTarget(event) {
    const measure = playableMeasure(event.target);
    if (!measure) return null;
    const direct = event.target.closest(eventSelector);
    if (direct) return direct;

    let nearest = null;
    let distance = Infinity;
    for (const symbol of measure.querySelectorAll(eventSelector)) {
        const bounds = (symbol.querySelector('.notehead') ?? symbol).getBoundingClientRect();
        if (bounds.width <= 0 || bounds.height <= 0) continue;
        const dx = event.clientX - (bounds.left + bounds.width / 2);
        const dy = event.clientY - (bounds.top + bounds.height / 2);
        const squared = dx * dx + dy * dy;
        if (squared < distance) {
            nearest = symbol;
            distance = squared;
        }
    }
    return nearest;
}

function playMeasure(target) {
    const measure = playableMeasure(target);
    if (!measure) return false;
    const index = parseMeasureID(measure.id);
    if (index === null) return false;
    window.webkit?.messageHandlers.engravedMeasure?.postMessage(index);
    return true;
}

function finishPress() {
    if (press) clearTimeout(press.timer);
    press = null;
}

function cancelPress() {
    if (press) suppressClick = true;
    finishPress();
}

score.addEventListener('pointerdown', event => {
    if (!event.isPrimary) return;
    heldSymbol = null;
    if (event.button !== 0) return;
    finishPress();
    suppressClick = false;
    if (event.ctrlKey || !playableMeasure(event.target)) return;
    press = {
        id: event.pointerId, x: event.clientX, y: event.clientY,
        timer: setTimeout(() => {
            suppressClick = true;
            if (score.contains(event.target)) {
                heldSymbol = editTarget(event);
                if (heldSymbol) editSymbol(heldSymbol);
            }
        }, holdTime)
    };
});

window.addEventListener('pointermove', event => {
    if (press?.id !== event.pointerId) return;
    if (Math.hypot(event.clientX - press.x, event.clientY - press.y) > movementTolerance) cancelPress();
});
window.addEventListener('pointerup', event => {
    if (press?.id === event.pointerId) finishPress();
});
window.addEventListener('pointercancel', event => {
    if (press?.id === event.pointerId) cancelPress();
});
window.addEventListener('blur', cancelPress);
window.addEventListener('scroll', cancelPress, { passive: true });

score.addEventListener('contextmenu', event => {
    if (!playableMeasure(event.target)) return;
    const symbol = heldSymbol ?? editTarget(event);
    if (!symbol) return;
    event.preventDefault();
    cancelPress();
    suppressClick = true;
    if (!heldSymbol) editSymbol(symbol);
});

score.addEventListener('click', event => {
    if (event.button !== 0 || event.ctrlKey) return;
    if (suppressClick) {
        suppressClick = false;
        return;
    }
    if (event.detail === 0 && editSymbol(event.target)) return;
    playMeasure(event.target);
});
score.addEventListener('keydown', event => {
    if (event.key !== 'Enter' && event.key !== ' ') return;
    event.preventDefault();
    if (!event.repeat && !editSymbol(event.target)) playMeasure(event.target);
});

new ResizeObserver(() => {
    if (!loaded || renderedWidth === score.clientWidth) return;
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
        const width = configurePage();
        toolkit.redoLayout();
        displayPages(width);
    }, 130);
}).observe(score);

window.engravedScore = {
    async load(xml, labels) {
        try {
            toolkit = await ready;
            measures = labels;
            const width = configurePage();
            if (!toolkit.loadData(xml) || !toolkit.getPageCount()) {
                throw new Error('The notation renderer could not read this score.');
            }
            displayPages(width);
            loaded = true;
            status.hidden = true;
            return score.querySelectorAll('g.measure').length;
        } catch (error) {
            status.textContent = 'Couldn’t draw this score. Use the Notes tab to follow playback.';
            throw error;
        }
    },
    highlight(index) { updateHighlight(index, true); }
};
