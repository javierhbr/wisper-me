'use strict';

const timer = document.getElementById('timer');
const shortcut = document.getElementById('shortcut');
const meter = document.getElementById('meter');
const bars = Array.from({ length: 35 }, () => document.createElement('span'));
meter.append(...bars);

window.indicator.onMeter(({ seconds, level, shortcutAvailable }) => {
  timer.textContent = [Math.floor(seconds / 60), seconds % 60].map((part) => String(part).padStart(2, '0')).join(':');
  const activeBars = Math.max(1, Math.round(level * bars.length));
  bars.forEach((bar, index) => bar.classList.toggle('active', index < activeBars));
  shortcut.textContent = shortcutAvailable ? '⌃ ⌥ Space to finish' : 'Stop to transcribe';
});

document.getElementById('finish').addEventListener('click', window.indicator.finish);
document.getElementById('cancel').addEventListener('click', window.indicator.cancel);
