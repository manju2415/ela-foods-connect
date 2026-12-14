import { useNavigate } from "react-router-dom";
import { useCart } from "@/contexts/CartContext";
import { useAuth } from "@/contexts/AuthContext";
import { useMemberPricing } from "@/hooks/useMemberPricing";
import { useShippingSettings } from "@/hooks/useShippingSettings";
import { Button } from "@/components/ui/button";
import {
  Sheet,
  SheetContent,
  SheetHeader,
  SheetTitle,
  SheetFooter,
} from "@/components/ui/sheet";
import { Separator } from "@/components/ui/separator";
import { useStorePickupStockMap } from "@/hooks/useStorePickupStock";
import { CartStockNote } from "@/components/CartStockNote";
import { Minus, Plus, Trash2, ShoppingBag, ArrowLeft, Store } from "lucide-react";
import { CartOfferProgress } from "@/components/offers/CartOfferProgress";
import { useCartOfferPreview, useOfferIndex } from "@/hooks/useOffers";
import { lineTotal } from "@/lib/offers";

interface CartSheetProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

const CartSheet = ({ open, onOpenChange }: CartSheetProps) => {
  const { items, loading, updateQuantity, removeFromCart, totalItems, totalPrice, memberTotalPrice } = useCart();
  const { user } = useAuth();
  const memberPricing = useMemberPricing();
  const { data: pickupStockMap } = useStorePickupStockMap(items.map((item) => item.product_id));
  const navigate = useNavigate();
  const { calculateShipping } = useShippingSettings();
  const clientTotalPrice = memberPricing ? memberTotalPrice : totalPrice;
  // Offers: while switched on, the signed-in shopper's cart is priced by the
  // server (offer units, savings, ₹9 progress). Otherwise exactly as before.
  const { enabled: offersOn, index: offerIndex } = useOfferIndex();
  const { data: offerPreview } = useCartOfferPreview(user ? items : []);
  const serverPriced = offersOn && !!user && !!offerPreview?.enabled && offerPreview.signed_in === true && !offerPreview.error
    && typeof offerPreview.subtotal === "number";
  const offerLinesByCartLine = new Map<number, NonNullable<typeof offerPreview>["lines"]>();
  if (serverPriced) {
    for (const l of offerPreview?.lines ?? []) {
      if (l.cart_line) offerLinesByCartLine.set(l.cart_line, [...(offerLinesByCartLine.get(l.cart_line) ?? []), l]);
    }
  }
  const displayTotalPrice = serverPriced ? Number(offerPreview!.subtotal) : clientTotalPrice;
  // Promotional units don't count toward free delivery (same rule as the server).
  const shippingAmount = calculateShipping(serverPriced ? Number(offerPreview!.regular_subtotal ?? displayTotalPrice) : displayTotalPrice);
  const cartTotal = displayTotalPrice + shippingAmount;
  const guestOfferItems = offersOn && !user && items.some((item) => offerIndex.forItem(item.product_id, item.variant_id ?? null).length > 0);

  const handleCheckout = () => {
    onOpenChange(false);
    if (user) {
      navigate("/checkout");
    } else {
      navigate("/guest-checkout");
    }
  };

  const handleLogin = () => {
    onOpenChange(false);
    navigate("/auth");
  };

  const handleGuestCheckout = () => {
    onOpenChange(false);
    navigate("/guest-checkout");
  };

  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetContent className="flex flex-col w-full sm:max-w-lg lg:max-w-xl p-4 sm:p-6 safe-area-pb">
        <SheetHeader className="space-y-2 text-left">
          <Button
            variant="ghost"
            size="sm"
            onClick={() => {
              onOpenChange(false);
              navigate("/products");
            }}
            className="w-fit -ml-2 pl-2 pr-3 text-muted-foreground hover:text-foreground"
          >
            <ArrowLeft className="h-4 w-4 mr-1 shrink-0" />
            Back to Products
          </Button>
          <SheetTitle className="flex items-center gap-2 text-base sm:text-lg">
            <ShoppingBag className="h-5 w-5 shrink-0" />
            <span className="truncate">Shopping Cart ({totalItems})</span>
          </SheetTitle>
        </SheetHeader>


        {items.length === 0 ? (
          <div className="flex-1 flex flex-col items-center justify-center gap-4">
            <ShoppingBag className="h-16 w-16 text-muted-foreground" />
            <p className="text-muted-foreground text-center">
              Your cart is empty
            </p>
            <Button
              variant="outline"
              onClick={() => {
                onOpenChange(false);
                navigate("/products");
              }}
            >
              Browse Products
            </Button>
          </div>
        ) : (
          <>
            <div className="flex-1 overflow-y-auto py-4 space-y-4 -mx-1 px-1">
              {items.map((item, idx) => {
                const regularUnit = memberPricing
                  ? (item.variant ? (item.variant.member_price ?? item.variant.price) : (item.product.member_price ?? item.product.price))
                  : (item.variant?.price ?? item.product.price);
                const offerLines = serverPriced ? offerLinesByCartLine.get(idx + 1) : undefined;
                return (
                <div key={item.id} className="flex gap-3 sm:gap-4">
                  <img
                    src={item.product.images?.[0] || "/placeholder.svg"}
                    alt={item.product.name}
                    loading="lazy"
                    className="w-16 h-16 sm:w-20 sm:h-20 shrink-0 object-cover rounded-lg"
                  />
                  <div className="flex-1 min-w-0">
                    <h4 className="font-medium text-sm sm:text-base text-foreground line-clamp-2">
                      {item.product.name}

                    </h4>
                    {item.variant?.label && (
                      <p className="text-xs text-muted-foreground">{item.variant.label}</p>
                    )}
                    <p className="text-primary font-semibold">
                      ₹{regularUnit}
                    </p>
                    {offerLines && offerLines.length > 0 && (
                      <p className="text-xs font-medium text-rose-700 dark:text-rose-300">
                        {offerLines.map((l) => `${l.units} × ₹${Number(l.unit_price)} offer`).join(" + ")}
                        {" · line total ₹"}{lineTotal(item.quantity, Number(regularUnit), offerLines).toFixed(2)}
                      </p>
                    )}
                    <CartStockNote
                        quantity={item.quantity}
                        stock={item.variant ? item.variant.stock_quantity : item.product.stock_quantity}
                        pickupStock={pickupStockMap?.get(item.product_id)}
                      />
                    <div className="flex items-center gap-2 mt-2">
                      <Button
                        variant="outline"
                        size="icon"
                        className="h-8 w-8"
                        onClick={() => updateQuantity(item.id, item.quantity - 1)}
                      >
                        <Minus className="h-4 w-4" />
                      </Button>
                      <span className="w-8 text-center font-medium">
                        {item.quantity}
                      </span>
                      <Button
                        variant="outline"
                        size="icon"
                        className="h-8 w-8"
                        onClick={() => updateQuantity(item.id, item.quantity + 1)}
                      >
                        <Plus className="h-4 w-4" />
                      </Button>
                      <Button
                        variant="ghost"
                        size="icon"
                        className="h-8 w-8 text-destructive hover:text-destructive ml-auto"
                        onClick={() => removeFromCart(item.id)}
                      >
                        <Trash2 className="h-4 w-4" />
                      </Button>
                    </div>
                  </div>
                </div>
                );
              })}
            </div>

            <div className="border-t pt-4 space-y-4">
              {serverPriced && <CartOfferProgress preview={offerPreview} onNavigate={() => onOpenChange(false)} />}
              {guestOfferItems && (
                <p className="rounded-lg border border-rose-200 bg-rose-50/60 p-3 text-sm dark:border-rose-900/60 dark:bg-rose-950/20">
                  <button type="button" onClick={handleLogin} className="font-semibold text-primary hover:underline">Log in</button>
                  {" "}to get offer prices on items in your cart.
                </p>
              )}
              <div className="space-y-2">
                <div className="flex justify-between text-sm">
                  <span className="text-muted-foreground">Subtotal</span>
                  <span>₹{displayTotalPrice.toFixed(2)}</span>
                </div>
                <div className="flex justify-between text-sm">
                  <span className="text-muted-foreground">Shipping</span>
                  {shippingAmount === 0 ? (
                    <span className="text-green-600">Free</span>
                  ) : (
                    <span>₹{shippingAmount.toFixed(2)}</span>
                  )}
                </div>
                <Separator />
                <div className="flex justify-between font-semibold text-lg">
                  <span>Total</span>
                  <span className="text-primary">₹{cartTotal.toFixed(2)}</span>
                </div>
              </div>

              <SheetFooter className="flex-col gap-2 sm:flex-col">
                <Button className="w-full" size="lg" onClick={handleCheckout}>
                  Proceed to Checkout
                </Button>
                <Button
                  variant="outline"
                  size="lg"
                  className="w-full"
                  onClick={() => {
                    onOpenChange(false);
                    navigate("/products");
                  }}
                >
                  <Store className="h-4 w-4 mr-2" />
                  Continue Shopping
                </Button>
              </SheetFooter>
            </div>
          </>
        )}
      </SheetContent>
    </Sheet>
  );
};

export default CartSheet;
