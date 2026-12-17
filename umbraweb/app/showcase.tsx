"use client";

import { useState } from "react";

const views = [
  ["swiftui", "SwiftUI", "Swift source with a live iPhone preview", "M7 6l-6 6 6 6m10-12 6 6-6 6M14 3l-4 18"],
  ["ai", "AI Agent", "Agent chat docked alongside Java code", "M10 4Q11 13 19 14Q11 15 10 23Q9 15 1 14Q9 13 10 4ZM19 1v7m-3.5-3.5h7"],
  ["diagram", "Diagrams", "Class relationships in a Java project", "M9 2h6v5H9zM2 17h6v5H2zm14 0h6v5h-6zM12 7v5M5 17v-5h14v5"],
  ["git", "Git", "Commit graph and source diff", "M8 5a3 3 0 1 1-6 0 3 3 0 1 1 6 0M5 8v8m3 3a3 3 0 1 1-6 0 3 3 0 1 1 6 0M22 5a3 3 0 1 1-6 0 3 3 0 1 1 6 0M19 8q0 7-12 9"],
];

export function Showcase() {
  const [requested, select] = useState(0);
  const [[active, previous], show] = useState([0, -1]);
  const [file, , alt] = views[active];
  return (
    <div className="showcase">
      <div className="switch" role="group" aria-label="Product screenshots">
        {views.map(([id, title, , path], i) => (
          <button key={id} aria-pressed={requested === i} onClick={() => {
            select(i);
            if (i === previous) show([i, active]);
          }}>
            <svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinejoin="round" strokeLinecap="round" aria-hidden="true"><path d={path}/></svg>
            {title}
          </button>
        ))}
      </div>
      <a className="screen" href={`/shots/${file}.png`} aria-label={`Full-size screenshot of ${alt}`}>
        {views.map(([id, , description], i) => {
          if (i !== active && i !== requested && i !== previous) return null;
          return (
            <img key={id} src={`/shots/${id}.png`} alt={description}
              aria-hidden={i !== active} fetchPriority="high"
              onLoad={() => { if (i === requested && i !== active) show([i, active]); }}
              onError={() => { if (i === requested) select(active); }}
            />
          );
        })}
      </a>
    </div>
  );
}
