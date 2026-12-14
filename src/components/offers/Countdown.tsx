import { useEffect, useState } from "react";
import { Clock } from "lucide-react";
import { countdownText } from "@/lib/offers";

/** "Ends in 2h 05m 09s"; renders nothing once the end has passed. */
export function Countdown({ endsAt, prefix = "Ends in", className = "" }: { endsAt: string | null; prefix?: string; className?: string }) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!endsAt) return;
    const t = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(t);
  }, [endsAt]);
  const text = countdownText(endsAt, now);
  if (!text) return null;
  return (
    <span className={`inline-flex items-center gap-1 tabular-nums ${className}`} aria-live="off">
      <Clock className="h-3.5 w-3.5" />
      {prefix} {text}
    </span>
  );
}
