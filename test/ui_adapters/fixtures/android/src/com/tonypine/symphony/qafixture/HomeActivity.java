package com.tonypine.symphony.qafixture;

import android.app.Activity;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.ContextMenu;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

/**
 * The conformance suite's home view: Save sets the status to Saved, Name takes typing, Items
 * scrolls past the view, Hang blocks the main thread for 8 seconds (well past the suite's 2 second
 * bound), and a long press on Save opens its context menu, Copy.
 */
public final class HomeActivity extends Activity {
  private static final int ITEM_COUNT = 30;
  private static final int ITEM_HEIGHT_DP = 48;
  private static final int ITEMS_HEIGHT_DP = 240;
  private static final long HANG_MS = 8_000;

  @Override
  protected void onCreate(Bundle state) {
    super.onCreate(state);
    LinearLayout page = new LinearLayout(this);
    page.setOrientation(LinearLayout.VERTICAL);
    int padding = dp(16);
    page.setPadding(padding, padding, padding, padding);

    TextView status = new TextView(this);
    status.setId(R.id.status);
    status.setText("Ready");

    Button save = new Button(this);
    save.setId(R.id.save);
    save.setText("Save");
    save.setOnClickListener(view -> status.setText("Saved"));
    registerForContextMenu(save);

    EditText name = new EditText(this);
    name.setId(R.id.name);
    name.setHint("Name");
    name.setContentDescription("Name");
    name.setSingleLine(true);

    ScrollView items = new ScrollView(this);
    items.setId(R.id.items);
    items.setContentDescription("Items");
    LinearLayout list = new LinearLayout(this);
    list.setOrientation(LinearLayout.VERTICAL);
    for (int index = 1; index <= ITEM_COUNT; index++) {
      TextView item = new TextView(this);
      item.setText("Item " + index);
      item.setMinHeight(dp(ITEM_HEIGHT_DP));
      list.addView(item);
    }
    items.addView(list);

    Button hang = new Button(this);
    hang.setId(R.id.hang);
    hang.setText("Hang");
    hang.setOnClickListener(view -> new Handler(Looper.getMainLooper()).post(() -> SystemClock.sleep(HANG_MS)));

    page.addView(save);
    page.addView(name);
    page.addView(status);
    page.addView(items, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(ITEMS_HEIGHT_DP)));
    page.addView(hang);
    setContentView(page);
  }

  @Override
  public void onCreateContextMenu(ContextMenu menu, View view, ContextMenu.ContextMenuInfo info) {
    menu.add(0, R.id.copy, 0, "Copy");
  }

  private int dp(int value) {
    return Math.round(value * getResources().getDisplayMetrics().density);
  }
}
