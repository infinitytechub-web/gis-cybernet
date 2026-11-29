import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { MemoryRouter } from "react-router-dom";
import GpsDownload from "@/pages/GpsDownload";

const mocks = vi.hoisted(() => ({ invoke: vi.fn(), download: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { functions: { invoke: mocks.invoke } } }));
vi.mock("@/lib/download-utils", () => ({ downloadBlob: mocks.download }));
afterEach(() => { cleanup(); vi.resetAllMocks(); });
const owner = "00000000-0000-0000-0000-000000000001";
const path = `gps-auth-exports/${owner}/global/1800000000000/${owner}_gps.csv`;
function open() {
  render(<MemoryRouter initialEntries={[`/gps-download?object=${encodeURIComponent(path)}`]}><GpsDownload /></MemoryRouter>);
}
describe("GPS shared download flow", () => {
  it("downloads CSV only after an authorized response", async () => {
    const file = new Blob(["latitude,longitude\n5.6,-0.2"]);
    mocks.invoke.mockResolvedValue({ data: file, error: null });
    open();
    await userEvent.click(screen.getByRole("button", { name: "Download CSV" }));
    await waitFor(() => expect(mocks.download).toHaveBeenCalledWith(file, "gps.csv"));
    expect(mocks.invoke).toHaveBeenCalledWith("gps-cloud-export", { body: { action: "download", objectPath: path } });
  });
  it("does not save a file when permission is revoked", async () => {
    mocks.invoke.mockResolvedValue({ data: null, error: new Error("Forbidden") });
    open();
    await userEvent.click(screen.getByRole("button", { name: "Download CSV" }));
    await waitFor(() => expect(mocks.invoke).toHaveBeenCalledOnce());
    expect(mocks.download).not.toHaveBeenCalled();
  });
  it("does not turn an error response into a downloadable file", async () => {
    mocks.invoke.mockResolvedValue({ data: { error: "Not permitted" }, error: null });
    open();
    await userEvent.click(screen.getByRole("button", { name: "Download CSV" }));
    await waitFor(() => expect(mocks.invoke).toHaveBeenCalledOnce());
    expect(mocks.download).not.toHaveBeenCalled();
  });
});