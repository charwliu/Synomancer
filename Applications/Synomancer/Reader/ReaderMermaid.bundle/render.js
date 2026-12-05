"use strict";

async function renderNoteMermaid(source, dark) {
    const layout = document.getElementById("layout");
    mermaid.initialize({
        startOnLoad: false,
        securityLevel: "strict",
        htmlLabels: false,
        theme: dark ? "dark" : "default",
        suppressErrorRendering: true,
        maxTextSize: 50000,
        maxEdges: 500
    });
    try {
        const { svg } = await mermaid.render("noteDiagram", source, layout);
        const document = new DOMParser().parseFromString(svg, "image/svg+xml");
        const root = document.documentElement;
        if (root.localName !== "svg") return null;
        const { width, height } = root.viewBox.baseVal;
        if (!(width > 0 && height > 0)) return null;

        // The native attachment uses half these dimensions for a Retina image.
        const scale = 2 * Math.min(1, 1100 / width, 1100 / height);
        const pixelWidth = Math.max(1, Math.ceil(width * scale));
        const pixelHeight = Math.max(1, Math.ceil(height * scale));
        root.removeAttribute("style");
        root.setAttribute("width", pixelWidth);
        root.setAttribute("height", pixelHeight);

        const image = new Image();
        image.src = "data:image/svg+xml;charset=utf-8," +
            encodeURIComponent(new XMLSerializer().serializeToString(root));
        await image.decode();

        const canvas = layout.ownerDocument.createElement("canvas");
        canvas.width = pixelWidth;
        canvas.height = pixelHeight;
        const context = canvas.getContext("2d");
        context.drawImage(image, 0, 0);
        return canvas.toDataURL("image/png").split(",")[1];
    } catch {
        return null;
    } finally {
        layout.replaceChildren();
    }
}
