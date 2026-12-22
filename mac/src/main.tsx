import React from "react";
import { createRoot } from "react-dom/client";
import { isTauri } from "@tauri-apps/api/core";
import App from "./App";
import "./styles.css";
// In the app the sidebar shows the native window material; the browser preview paints a fallback.
if (isTauri()) document.documentElement.classList.add("tauri");
createRoot(document.getElementById("root")!).render(<App />);
