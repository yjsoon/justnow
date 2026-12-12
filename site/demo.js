// Plays the real JustNow screen recordings as chapters. Recorded on a disposable
// Mac with a demo remark in a form; nothing comes from a personal screen history.
(() => {
  const demo = document.getElementById("demo");
  if (!demo) return;

  const video = demo.querySelector(".demo-video");
  const caption = demo.querySelector(".demo-caption");
  const playButton = demo.querySelector(".demo-play");
  const chapterButtons = [...demo.querySelectorAll("[data-chapter]")];
  const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)").matches;

  // The intro precedes chapter zero, so links and the loop skip it.
  const intro = { name: "intro", caption: "Quit before saving? Rewind to copy what you typed." };
  const chapters = [
    { name: "rewind", caption: "Oops, <kbd>&#8984;Q</kbd>. <kbd>&#8984;&#8997;J</kbd>, <kbd>&larr;</kbd>, and it&rsquo;s back." },
    { name: "text", caption: "Drag over it. Copied, ready to paste." },
    { name: "image", caption: "<kbd>&#8984;</kbd>-drag to save just the bit you want." },
    { name: "search", caption: "Press <kbd>/</kbd> and type. Found it." },
    { name: "pause", caption: "Pause any time from the menu bar." },
  ];

  const ring = demo.querySelector(".demo-ring-progress");

  let current = 0;
  // Set once someone presses pause, so scrolling back does not restart it.
  let userPaused = false;

  function setPlaying(playing) {
    playButton.setAttribute("aria-label", playing ? "Pause demo" : "Play demo");
    playButton.setAttribute("aria-pressed", String(playing));
    if (playing) requestAnimationFrame(tick);
  }

  // The ring fills with the current chapter's progress.
  function drawProgress() {
    const fraction = video.duration ? video.currentTime / video.duration : 0;
    ring.style.strokeDashoffset = String(100 - fraction * 100);
  }

  function tick() {
    drawProgress();
    if (!video.paused) requestAnimationFrame(tick);
  }

  function show(i, play) {
    current = i;
    const { name, caption: text } = i === -1 ? intro : chapters[i];
    video.src = `/assets/demo/${name}.mp4`;
    video.poster = `/assets/demo/${name}.jpg`;
    caption.innerHTML = text;
    chapterButtons.forEach((b, j) => b.setAttribute("aria-current", j === i ? "step" : "false"));
    drawProgress();
    if (play) video.play().catch(() => setPlaying(false));
  }

  video.addEventListener("play", () => setPlaying(true));
  video.addEventListener("pause", () => setPlaying(false));
  video.addEventListener("seeked", drawProgress);
  // Each chapter leads into the next; Pause wraps back to Rewind.
  video.addEventListener("ended", () => show((current + 1) % chapters.length, true));

  let inView = false;

  // Playing starts only in view: bring the video back when it has scrolled
  // away, so the observer can pause it again when the visitor leaves.
  function reveal() {
    if (inView) return;
    const target = demo.offsetHeight > window.innerHeight ? video : demo;
    target.scrollIntoView({ behavior: reduceMotion ? "auto" : "smooth", block: "center" });
  }

  function pick(i) {
    userPaused = false;
    reveal();
    show(i, true);
  }

  chapterButtons.forEach((b) => b.addEventListener("click", () => pick(Number(b.dataset.chapter))));

  playButton.addEventListener("click", () => {
    userPaused = !video.paused;
    if (video.paused) { reveal(); video.play(); } else video.pause();
  });

  document.querySelectorAll("[data-show-chapter]").forEach((link) => link.addEventListener("click", (e) => {
    e.preventDefault();
    pick(Number(link.dataset.showChapter));
    // Keep keyboard users in the player rather than back on the link.
    playButton.focus({ preventScroll: true });
  }));

  show(reduceMotion ? 0 : -1, false);
  // Start when the player scrolls into view; pause when it leaves.
  new IntersectionObserver((entries) => {
    for (const entry of entries) {
      inView = entry.intersectionRatio >= 0.5;
      if (inView && !userPaused && !reduceMotion) video.play().catch(() => {});
      else if (!inView) video.pause();
    }
  }, { threshold: 0.5 }).observe(video);
})();
