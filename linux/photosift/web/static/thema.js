{
  const q = matchMedia("(prefers-color-scheme: dark)");
  const setze = () => document.documentElement.setAttribute("data-bs-theme", q.matches ? "dark" : "light");
  setze();
  q.addEventListener("change", setze);
}
