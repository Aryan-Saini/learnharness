import assert from "node:assert/strict";
import * as fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { after, beforeEach, describe, it } from "node:test";
import { createCanvas } from "@napi-rs/canvas";
import type { ImageSnapshot, ShowImageDetails } from "../src/core/contracts.ts";
import type { FileAccessPolicy } from "../src/agent/tools/file-access.ts";

const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "lh-practice-show-image-")));
const allowedDir = path.join(root, "allowed");
const authFile = path.join(root, "private", "auth.json");
const priorAuth = process.env.LH_AUTH_FILE;
process.env.LH_AUTH_FILE = authFile;

await fs.mkdir(allowedDir, { recursive: true });
await fs.mkdir(path.dirname(authFile), { recursive: true });

const png = createCanvas(32, 24).toBuffer("image/png");
const allowedImage = path.join(allowedDir, "diagram.png");
await fs.writeFile(allowedImage, png);
await fs.writeFile(authFile, JSON.stringify({ synthetic: "token" }));

const { setFileAccessPolicy } = await import("../src/agent/tools/file-access.ts");
const { practiceTools } = await import("../src/agent/tools/practice.ts");
const { createShowImageTool } = await import("../src/agent/tools/show-image.ts");

let policy: FileAccessPolicy = { restricted: false, folders: [] };
beforeEach(() => {
	policy = { restricted: false, folders: [] };
	setFileAccessPolicy(() => policy);
});

after(async () => {
	setFileAccessPolicy(() => ({ restricted: false, folders: [] }));
	if (priorAuth === undefined) delete process.env.LH_AUTH_FILE;
	else process.env.LH_AUTH_FILE = priorAuth;
	await fs.rm(root, { recursive: true, force: true });
});

describe("practice show_image tool", () => {
	it("registers show_image when chatStore provides saveImageSnapshot and persists allowed local images", async () => {
		policy = { restricted: true, folders: [allowedDir] };
		const saved = new Map<string, ImageSnapshot>();
		const tools = practiceTools({
			chatId: "practice_1",
			chatStore: {
				getChat: () => ({ messages: [], kind: "practice" }),
				saveImageSnapshot(chatId, snapshotId, snapshot) {
					assert.equal(chatId, "practice_1");
					saved.set(snapshotId, snapshot);
				},
			},
		});

		assert.ok(tools.show_image, "practiceTools should expose show_image when saveImageSnapshot is available");
		const result = await tools.show_image.execute!("call_1", {
			path: allowedImage,
			caption: "Reference diagram",
		});
		const details = result.details as ShowImageDetails;
		assert.ok(details.snapshotId);
		assert.equal(details.caption, "Reference diagram");
		assert.equal(details.width, 32);
		assert.equal(details.height, 24);
		assert.equal(saved.size, 1);
		assert.ok(saved.has(details.snapshotId));
	});

	it("rejects images outside allowed folders under restricted policy and refuses auth.json", async () => {
		const saved = new Map<string, ImageSnapshot>();
		const tools = practiceTools({
			chatId: "practice_2",
			chatStore: {
				getChat: () => ({ messages: [], kind: "practice" }),
				saveImageSnapshot(_chatId, snapshotId, snapshot) {
					saved.set(snapshotId, snapshot);
				},
			},
		});

		assert.ok(tools.show_image, "practiceTools should expose show_image when saveImageSnapshot is available");
		const showImage = tools.show_image;

		policy = { restricted: true, folders: [] };
		await assert.rejects(
			() => showImage.execute!("call_2", { path: allowedImage }),
			/Access denied/i,
		);
		assert.equal(saved.size, 0);

		policy = { restricted: false, folders: [] };
		await assert.rejects(
			() => showImage.execute!("call_3", { path: authFile }),
			/Access denied/i,
		);
		assert.equal(saved.size, 0);
	});

	it("omits show_image for backwards compatibility when chatStore lacks saveImageSnapshot", () => {
		const tools = practiceTools({
			chatId: "practice_legacy",
			chatStore: {
				getChat: () => ({ messages: [], kind: "practice" }),
			},
		});
		assert.equal("show_image" in tools, false);
	});

	it("omits dead visual reference in Practice show_image while keeping it in Teacher show_image", () => {
		const teacherTool = createShowImageTool({
			chatId: "c1",
			chatStore: { saveImageSnapshot: () => {} },
		});
		assert.match(teacherTool.description, /To draw marks on the image, call visual with its path instead\./);
		assert.match(teacherTool.description, /Visual results display automatically/);

		const practiceToolSet = practiceTools({
			chatId: "c1",
			chatStore: {
				getChat: () => ({ messages: [], kind: "practice" }),
				saveImageSnapshot: () => {},
			},
		});
		const practiceDesc = practiceToolSet.show_image!.description;
		assert.doesNotMatch(practiceDesc, /\bvisual\b/i);
		assert.doesNotMatch(practiceDesc, /To draw marks on the image/);
		assert.match(practiceDesc, /Show one of the learner's image files/);
		assert.match(practiceDesc, /use read to look at it/);
	});
});

/** A valid two-page PDF, ASCII-only so string offsets are byte offsets. */
function twoPagePdf(): Uint8Array {
	const objects = [
		"",
		"<</Type/Catalog/Pages 2 0 R>>",
		"<</Type/Pages/Kids[3 0 R 4 0 R]/Count 2>>",
		"<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]>>",
		"<</Type/Page/Parent 2 0 R/MediaBox[0 0 792 612]>>",
	];
	let pdf = "%PDF-1.4\n";
	const offsets: number[] = [];
	for (let id = 1; id < objects.length; id++) {
		offsets[id] = pdf.length;
		pdf += `${id} 0 obj\n${objects[id]}\nendobj\n`;
	}
	const xref = pdf.length;
	pdf += `xref\n0 ${objects.length}\n0000000000 65535 f \n`;
	for (let id = 1; id < objects.length; id++) pdf += `${String(offsets[id]!).padStart(10, "0")} 00000 n \n`;
	pdf += `trailer\n<</Size ${objects.length}/Root 1 0 R>>\nstartxref\n${xref}\n%%EOF\n`;
	return new TextEncoder().encode(pdf);
}

describe("show_image with a PDF page (fork)", () => {
	it("renders the page locally and stores it like an image; a PDF without page is refused", async () => {
		const pdfPath = path.join(allowedDir, "slides.pdf");
		await fs.writeFile(pdfPath, twoPagePdf());
		const saved = new Map<string, ImageSnapshot>();
		const tool = createShowImageTool({ chatId: "teach_1", chatStore: { saveImageSnapshot: (_c, id, snap) => void saved.set(id, snap) } });

		const result = await tool.execute!("call_pdf", { path: pdfPath, page: 2, caption: "Slide 2" });
		const details = result.details as ShowImageDetails;
		assert.ok(details.width > details.height, "page 2 is landscape");
		assert.equal(details.caption, "Slide 2");
		assert.ok(saved.has(details.snapshotId));
		assert.match(result.content.map((c) => ("text" in c ? c.text : "")).join(""), /page 2/);

		await assert.rejects(() => tool.execute!("call_nopage", { path: pdfPath }), /needs `page`/);
		await assert.rejects(() => tool.execute!("call_badpage", { path: pdfPath, page: 9 }), /page 9 does not exist/);
	});
});
