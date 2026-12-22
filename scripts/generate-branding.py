from pathlib import Path
import xml.etree.ElementTree as ET
r=Path(__file__).resolve().parents[1]
p=ET.parse(r/'branding/operator.svg').getroot()[0].attrib['d']
def tile(bg,ink,rounded=True):
 rect='<rect x="42" y="42" width="940" height="940" rx="225"' if rounded else '<rect width="1024" height="1024"'
 return f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">{rect} fill="{bg}"/><g transform="translate(265 228.5)" stroke="{ink}" stroke-width="54" stroke-linecap="round" fill="none"><path d="{p}"/></g></svg>\n'
for file,bg,ink in [('mac/src-tauri/icons/source.svg','white','black'),('server/web/public/favicon.svg','white','black')]:
 (r/file).write_text(tile(bg,ink))
(r/'branding/ios-icon.svg').write_text(tile('white','black',False))
(r/'server/web/public/assets/favicon.svg').write_text(tile('white','black'))
(r/'server/web/resources/js/components/app-logo-icon.tsx').write_text('''import type { SVGAttributes } from "react";

/** Generated from branding/operator.svg. */
export default function AppLogoIcon(props: SVGAttributes<SVGElement>) {
    return (
        <svg {...props} viewBox="0 0 494 567" xmlns="http://www.w3.org/2000/svg" fill="none">
            <path
                d="'''+p+'''"
                stroke="currentColor"
                strokeWidth="54"
                strokeLinecap="round"
            />
        </svg>
    );
}
''')
(r/'branding/mark-square.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><g transform="translate(265 228.5)" stroke="black" stroke-width="54" stroke-linecap="round" fill="none"><path d="{p}"/></g></svg>\n')
# Operator's template tray icon retains its solid tile.
mark=f'<path d="{p}" transform="translate(17.18 15) scale(.06)" fill="none" stroke-width="54" stroke-linecap="round"'
(r/'mac/src-tauri/icons/tray.svg').write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><mask id="bars"><rect width="64" height="64" fill="white"/>{mark} stroke="black"/></mask></defs><rect x="7" y="8" width="50" height="48" rx="13" fill="white" mask="url(#bars)"/></svg>\n')
