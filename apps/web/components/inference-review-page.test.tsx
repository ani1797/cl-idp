import { type ComponentProps, type ReactNode, useEffect, useRef } from "react";

import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";

import { InferenceReviewPage } from "@/components/inference-review-page";
import { renderWithSession } from "@/components/test-utils";
import {
  getOverlayBounds,
  scaleBoundingBoxPoints,
} from "@/lib/inference-review";
import { api, type BusinessProcess, type Job } from "@/lib/api";

const {
  pushMock,
  replaceMock,
  setSearch,
  getSearch,
  toastErrorMock,
} = vi.hoisted(() => {
  let currentSearch = "";

  return {
    pushMock: vi.fn(),
    replaceMock: vi.fn(),
    setSearch: (value: string) => {
      currentSearch = value.startsWith("?") ? value.slice(1) : value;
    },
    getSearch: () => currentSearch,
    toastErrorMock: vi.fn(),
  };
});

vi.mock("next/link", () => ({
  default: ({ href, children, ...props }: ComponentProps<"a">) => (
    <a href={href} {...props}>
      {children}
    </a>
  ),
}));

vi.mock("next/navigation", () => ({
  useRouter: () => ({
    push: pushMock,
    replace: replaceMock,
  }),
  useSearchParams: () => new URLSearchParams(getSearch()),
}));

vi.mock("sonner", () => ({
  toast: {
    error: toastErrorMock,
  },
}));

vi.mock("react-pdf", () => ({
  pdfjs: {
    GlobalWorkerOptions: {
      workerSrc: "",
    },
  },
  Document: ({
    children,
    onLoadSuccess,
  }: {
    children: ReactNode;
    onLoadSuccess?: (value: { numPages: number }) => void;
  }) => {
    const loadedRef = useRef(false);

    useEffect(() => {
      if (loadedRef.current) {
        return;
      }

      onLoadSuccess?.({ numPages: 2 });
      loadedRef.current = true;
    }, [onLoadSuccess]);

    return <div data-testid="pdf-document">{children}</div>;
  },
  Page: ({
    pageNumber,
    onRenderSuccess,
  }: {
    pageNumber: number;
    onRenderSuccess?: () => void;
  }) => {
    const renderedRef = useRef(false);

    useEffect(() => {
      if (renderedRef.current) {
        return;
      }

      onRenderSuccess?.();
      renderedRef.current = true;
    }, [onRenderSuccess]);

    return (
      <div data-testid="pdf-page">
        <canvas />
        PDF page {pageNumber}
      </div>
    );
  },
}));

vi.mock("@/lib/api", async () => {
  const actual = await vi.importActual<typeof import("@/lib/api")>("@/lib/api");
  return {
    ...actual,
    api: {
      ...actual.api,
      getProcess: vi.fn(),
      getJob: vi.fn(),
      getJobDocument: vi.fn(),
      reviewJob: vi.fn(),
      retryJob: vi.fn(),
    },
  };
});

vi.mock("@/lib/query", async () => {
  const actual = await vi.importActual<typeof import("@/lib/query")>("@/lib/query");
  return {
    ...actual,
    pollingIntervals: {
      jobs: {
        fastMs: 5,
        slowMs: 10,
      },
      analyzers: {
        fastMs: 5,
        slowMs: 10,
      },
      backoffAfterMs: 20,
      timeoutMs: 60,
    },
  };
});

const mockedApi = vi.mocked(api);

const baseProcess: BusinessProcess = {
  id: "process-1",
  name: "Invoice Intake",
  description: "Routes invoices for review.",
  allowedAnalyzerIds: ["invoice"],
  allowedAnalyzers: [{ id: "invoice", name: "Invoice" }],
  confidenceThreshold: 0.87,
  ownerEmail: "owner@example.com",
  routingAnalyzerStatus: "ready",
  createdAt: "2026-01-01T00:00:00Z",
  updatedAt: "2026-01-01T00:00:00Z",
};

const baseJob: Job = {
  id: "job-1",
  processId: "process-1",
  fileName: "invoice.pdf",
  status: "succeeded",
  submittedAt: "2026-01-02T00:00:00Z",
  detectedForm: "invoice",
  detectedFormName: "Invoice",
  fieldCount: 4,
  reviewedAt: undefined,
  pages: [
    { page: 1, width: 8.5, height: 11, unit: "inch", angle: 0 },
    { page: 2, width: 8.5, height: 11, unit: "inch", angle: 15 },
  ],
  confidenceViolations: ["/items/0/description"],
  fields: [
    {
      name: "invoiceNumber",
      path: "/invoiceNumber",
      type: "string",
      value: "INV-001",
      confidence: 0.98,
      page: 1,
      boundingBox: [0.1, 0.1, 0.25, 0.1, 0.25, 0.15, 0.1, 0.15],
    },
    {
      name: "vendor",
      path: "/vendor",
      type: "object",
      properties: {
        name: {
          name: "name",
          path: "/vendor/name",
          type: "string",
          value: "Contoso",
          confidence: 0.96,
          page: 1,
        },
      },
    },
    {
      name: "items",
      path: "/items",
      type: "array",
      items: [
        {
          name: "0",
          path: "/items/0",
          type: "object",
          properties: {
            description: {
              name: "description",
              path: "/items/0/description",
              type: "string",
              value: "Consulting",
              confidence: 0.42,
              page: 2,
              boundingBox: [0.2, 0.3, 0.5, 0.3, 0.5, 0.36, 0.2, 0.36],
            },
            quantity: {
              name: "quantity",
              path: "/items/0/quantity",
              type: "integer",
              value: 2,
              confidence: 0.91,
              page: 2,
            },
          },
        },
      ],
    },
  ],
};

function renderPage(job: Job = baseJob) {
  mockedApi.getJob.mockResolvedValue(job);
  return renderWithSession(
    <InferenceReviewPage processId="process-1" jobId={job.id} />,
  );
}

beforeAll(() => {
  Object.defineProperty(globalThis.URL, "createObjectURL", {
    writable: true,
    value: vi.fn(() => "blob:invoice"),
  });
  Object.defineProperty(globalThis.URL, "revokeObjectURL", {
    writable: true,
    value: vi.fn(),
  });
});

describe("InferenceReviewPage", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.useRealTimers();
    setSearch("");
    mockedApi.getProcess.mockResolvedValue(baseProcess);
    mockedApi.getJob.mockResolvedValue(baseJob);
    mockedApi.getJobDocument.mockResolvedValue(
      new Blob(["pdf"], { type: "application/pdf" }),
    );
    mockedApi.reviewJob.mockImplementation(async (_processId, _jobId, input) => ({
      ...baseJob,
      reviewedAt: "2026-01-02T01:00:00Z",
      confidenceViolations: (baseJob.confidenceViolations ?? []).filter(
        (path) => !input.fields.some((field) => field.path === path),
      ),
      fields: baseJob.fields,
    }));
    mockedApi.retryJob.mockResolvedValue({ jobId: "job-2" });
  });

  it("renders nested fields with indexed array groups and JSON pointer paths", async () => {
    renderPage();

    expect((await screen.findAllByText("Invoice Intake"))[0]).toBeInTheDocument();
    expect(screen.getByText("items")).toBeInTheDocument();
    expect(screen.getByText("[0]")).toBeInTheDocument();
    expect(screen.getAllByText("/items/0/description")[0]).toBeInTheDocument();
    expect(screen.getAllByText("/vendor/name")[0]).toBeInTheDocument();
  });

  it("shows the judge rollup pill and per-field finding pill when a completed review is present", async () => {
    renderPage({
      ...baseJob,
      judge: {
        status: "completed",
        recommendation: "fix",
        findings: [
          {
            path: "/items/0/description",
            extractedValue: "Consulting services",
            rationale: "The document shows an additional word.",
            verdict: "fix",
            suggestedValue: "Consulting services",
          },
        ],
        evaluatedAt: "2026-01-02T00:30:00Z",
        model: "gpt-4.1-mini",
      },
    });

    expect((await screen.findAllByText("FIX")).length).toBeGreaterThan(0);
  });

  it("omits the judge pill entirely when the job has no judge review", async () => {
    renderPage();

    await screen.findByText("Low confidence and still unreviewed");
    expect(screen.queryByText(/Judge recommends/i)).not.toBeInTheDocument();
  });

  it("applies the judge's suggested value to the field input when 'Use suggestion' is clicked", async () => {
    renderPage({
      ...baseJob,
      judge: {
        status: "completed",
        recommendation: "fix",
        findings: [
          {
            path: "/items/0/description",
            extractedValue: "Consulting servies",
            rationale: "The document reads 'Consulting services', not 'servies'.",
            verdict: "fix",
            suggestedValue: "Consulting services",
          },
        ],
        evaluatedAt: "2026-01-02T00:30:00Z",
        model: "gpt-4.1-mini",
      },
    });

    const useSuggestionButton = await screen.findByRole("button", { name: "Use suggestion" });
    fireEvent.click(useSuggestionButton);

    const input = screen.getByLabelText("/items/0/description") as HTMLInputElement;
    expect(input.value).toBe("Consulting services");
  });

  it("navigates to the field page when a field is focused", async () => {
    renderPage();

    expect(await screen.findByText("Page 1 of 2")).toBeInTheDocument();

    fireEvent.click(screen.getAllByText("/items/0/description")[0]);

    expect(await screen.findByText("Page 2 of 2")).toBeInTheDocument();
  });

  it("approves a low-confidence field, clears the warning, and enables save", async () => {
    renderPage();

    expect(await screen.findByText("Low confidence and still unreviewed")).toBeInTheDocument();

    const approveButton = screen.getByRole("button", { name: "Approve" });
    expect(approveButton).toBeDisabled();

    fireEvent.click(screen.getByRole("button", { name: "Approve description" }));

    await waitFor(() => {
      expect(screen.queryByText("Low confidence and still unreviewed")).not.toBeInTheDocument();
    });
    expect(approveButton).toBeEnabled();
  });

  it("does not flag low-confidence fields when the job has no aggregate-gated violations", async () => {
    renderPage({
      ...baseJob,
      id: "job-aggregate-pass",
      confidenceViolations: [],
    });

    expect((await screen.findAllByText("Invoice Intake"))[0]).toBeInTheDocument();
    expect(screen.queryByText("Low confidence and still unreviewed")).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Approve description" })).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Approve" })).toBeDisabled();
  });

  it("enables save after an edit even without approval", async () => {
    renderPage();

    expect(await screen.findByRole("button", { name: "Approve" })).toBeDisabled();

    fireEvent.change(screen.getByLabelText("/vendor/name"), {
      target: { value: "Fabrikam" },
    });

    expect(screen.getByRole("button", { name: "Approve" })).toBeEnabled();
  });

  it("saves only touched paths and returns to the encoded jobs backlog filter", async () => {
    setSearch("?from=%2Fprocesses%2Fprocess-1%2Fjobs%3Fstatus%3Dfailed");
    renderPage();

    expect((await screen.findAllByText("Invoice Intake"))[0]).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Approve description" }));
    fireEvent.change(screen.getByLabelText("/vendor/name"), {
      target: { value: "Fabrikam" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Approve" }));

    await waitFor(() => {
      expect(mockedApi.reviewJob).toHaveBeenCalledWith("process-1", "job-1", {
        fields: [
          { path: "/items/0/description", value: "Consulting" },
          { path: "/vendor/name", value: "Fabrikam" },
        ],
      });
    });
    expect(pushMock).toHaveBeenCalledWith("/processes/process-1/jobs?status=failed");
  });

  it("returns to the preserved origin when Back is clicked", async () => {
    setSearch("?from=%2Fprocesses%2Fprocess-1%2Fjobs%3Fstatus%3Dfailed");
    renderPage();

    expect((await screen.findAllByText("Invoice Intake"))[0]).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Reject" }));

    expect(pushMock).toHaveBeenCalledWith("/processes/process-1/jobs?status=failed");
  });

  it("shows the unclassified state with no save action", async () => {
    renderPage({
      ...baseJob,
      id: "job-unclassified",
      unclassified: true,
      detectedForm: null,
      detectedFormName: undefined,
      fields: [],
      fieldCount: 0,
      confidenceViolations: [],
    });

    expect(
      await screen.findByText("This document doesn’t match any accepted form."),
    ).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Upload another file" })).toHaveAttribute(
      "href",
      "/processes/process-1",
    );
  });

  it("shows the zero-fields state with no save action", async () => {
    renderPage({
      ...baseJob,
      id: "job-empty",
      fields: [],
      fieldCount: 0,
      confidenceViolations: [],
    });

    expect(await screen.findByText("No fields were extracted.")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument();
  });

  it("shows retry for failed jobs instead of the editor", async () => {
    renderPage({
      ...baseJob,
      id: "job-failed",
      status: "failed",
      error: "Content Understanding timed out.",
      fields: undefined,
      confidenceViolations: undefined,
    });

    expect(await screen.findByText("Job failed")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Retry" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument();
  });

  it("scales bounding boxes into expected pixel coordinates", () => {
    const points = scaleBoundingBoxPoints(
      [0.1, 0.2, 0.35, 0.2, 0.35, 0.4, 0.1, 0.4],
      800,
      1000,
    );
    const bounds = getOverlayBounds(points);

    expect(points).toEqual([
      { x: 80, y: 200 },
      { x: 280, y: 200 },
      { x: 280, y: 400 },
      { x: 80, y: 400 },
    ]);
    expect(bounds).toEqual({
      left: 80,
      top: 200,
      width: 200,
      height: 200,
    });
  });
});

describe("InferenceReviewPage box click scroll", () => {
  const originalScrollTo = HTMLElement.prototype.scrollTo;
  const originalMatchMedia = window.matchMedia;
  let scrollSpy: ReturnType<typeof vi.fn>;
  let windowScrollSpy: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    vi.clearAllMocks();
    vi.useRealTimers();
    setSearch("");
    mockedApi.getProcess.mockResolvedValue(baseProcess);
    mockedApi.getJobDocument.mockResolvedValue(new Blob(["pdf"], { type: "application/pdf" }));
    scrollSpy = vi.fn();
    windowScrollSpy = vi.fn();
    HTMLElement.prototype.scrollTo = scrollSpy as unknown as typeof HTMLElement.prototype.scrollTo;
    window.scrollTo = windowScrollSpy as unknown as typeof window.scrollTo;
  });

  afterEach(() => {
    HTMLElement.prototype.scrollTo = originalScrollTo;
    window.matchMedia = originalMatchMedia;
  });

  const card = (path: string) => document.querySelector<HTMLElement>(`[data-field-path="${path}"]`)!;
  const box = (path: string) => document.querySelector<SVGElement>(`polygon[data-box-path="${path}"]`);
  const list = () => document.querySelector<HTMLElement>(".overflow-y-auto")!;

  async function waitForBox(path: string) {
    await screen.findByText("Page 1 of 2");
    await waitFor(() => expect(box(path)).not.toBeNull());
    return box(path)!;
  }

  const deepJob: Job = {
    ...baseJob,
    fields: [
      {
        name: "a",
        path: "/a",
        type: "object",
        properties: {
          b: {
            name: "b",
            path: "/a/b",
            type: "object",
            properties: {
              leaf: {
                name: "leaf",
                path: "/a/b/leaf",
                type: "string",
                value: "x",
                confidence: 0.9,
                page: 1,
                boundingBox: [0.1, 0.1, 0.25, 0.1, 0.25, 0.15, 0.1, 0.15],
              },
            },
          },
        },
      },
      {
        name: "other",
        path: "/other",
        type: "object",
        properties: {
          x: { name: "x", path: "/other/x", type: "string", value: "y", confidence: 0.9, page: 1 },
        },
      },
    ],
  };

  it("scrolls only the field list to centre the card when a box is clicked", async () => {
    renderPage();
    fireEvent.click(await waitForBox("/invoiceNumber"));

    expect(scrollSpy).toHaveBeenCalledTimes(1);
    expect(scrollSpy.mock.contexts[0]).toBe(list());
    expect(list().contains(card("/invoiceNumber"))).toBe(true);
    expect(scrollSpy.mock.calls[0][0]).toMatchObject({ behavior: "smooth" });
    expect(card("/invoiceNumber").className).toContain("border-primary");
    expect(windowScrollSpy).not.toHaveBeenCalled();
  });

  it("computes the offset that centres the card in the list", async () => {
    renderPage();
    const target = await waitForBox("/invoiceNumber");
    const container = list();
    container.scrollTop = 100;
    Object.defineProperty(container, "clientHeight", { configurable: true, value: 400 });
    container.getBoundingClientRect = () => ({ top: 50, height: 400 }) as DOMRect;
    card("/invoiceNumber").getBoundingClientRect = () => ({ top: 650, height: 100 }) as DOMRect;

    fireEvent.click(target);

    // 100 + (650 - 50) - (400 - 100) / 2
    expect(scrollSpy.mock.calls[0][0]).toEqual({ top: 550, behavior: "smooth" });
  });

  it("uses instant scrolling when reduced motion is preferred", async () => {
    window.matchMedia = vi.fn().mockReturnValue({ matches: true }) as unknown as typeof window.matchMedia;
    renderPage();
    fireEvent.click(await waitForBox("/invoiceNumber"));

    expect(scrollSpy.mock.calls[0][0]).toMatchObject({ behavior: "auto" });
  });

  it("opens a collapsed group before scrolling to a card inside it", async () => {
    mockedApi.getJob.mockResolvedValue(deepJob);
    renderPage(deepJob);
    const target = await waitForBox("/a/b/leaf");
    const ancestors = Array.from(document.querySelectorAll("details")).filter((d) =>
      d.contains(card("/a/b/leaf")),
    );
    const unrelated = Array.from(document.querySelectorAll("details")).filter((d) => !ancestors.includes(d));
    expect(ancestors).toHaveLength(2);
    [...ancestors, ...unrelated].forEach((d) => {
      d.open = false;
    });

    const openAtScroll: boolean[] = [];
    scrollSpy.mockImplementation(() => {
      openAtScroll.push(...ancestors.map((d) => d.open));
    });
    fireEvent.click(target);

    expect(scrollSpy).toHaveBeenCalledTimes(1);
    expect(openAtScroll).toEqual([true, true]);
    expect(unrelated.length).toBeGreaterThan(0);
    unrelated.forEach((d) => expect(d.open).toBe(false));
  });

  it("scrolls to a card on another page after the page switches", async () => {
    renderPage();
    await screen.findByText("Page 1 of 2");
    fireEvent.click(screen.getAllByText("/items/0/description")[0]);
    expect(await screen.findByText("Page 2 of 2")).toBeInTheDocument();
    expect(scrollSpy).not.toHaveBeenCalled();

    await waitFor(() => expect(box("/items/0/description")).not.toBeNull());
    fireEvent.click(box("/items/0/description")!);

    expect(scrollSpy).toHaveBeenCalledTimes(1);
    expect(within(list()).getAllByText("/items/0/description").length).toBeGreaterThan(0);
    expect(screen.getByText("Page 2 of 2")).toBeInTheDocument();
  });

  it("does not scroll when a field card is clicked, but still switches page and highlights", async () => {
    renderPage();
    await screen.findByText("Page 1 of 2");

    fireEvent.click(card("/items/0/description"));

    expect(await screen.findByText("Page 2 of 2")).toBeInTheDocument();
    expect(card("/items/0/description").className).toContain("border-primary");
    await waitFor(() => expect(box("/items/0/description")).not.toBeNull());
    expect(box("/items/0/description")!.getAttribute("class")).toContain("opacity-100");
    expect(scrollSpy).not.toHaveBeenCalled();
    expect(windowScrollSpy).not.toHaveBeenCalled();
  });

  it("scrolls again when the same box is clicked twice", async () => {
    renderPage();
    const target = await waitForBox("/invoiceNumber");

    fireEvent.click(target);
    fireEvent.click(target);

    expect(scrollSpy).toHaveBeenCalledTimes(2);
  });

  it("does not scroll when editing a value", async () => {
    renderPage();
    await screen.findByText("Page 1 of 2");

    fireEvent.change(screen.getByLabelText("/vendor/name"), { target: { value: "Fabrikam" } });

    expect(scrollSpy).not.toHaveBeenCalled();
  });

  it("does nothing for a field without a box", async () => {
    renderPage();
    await waitForBox("/invoiceNumber");

    expect(box("/vendor/name")).toBeNull();
    expect(scrollSpy).not.toHaveBeenCalled();
  });
});
