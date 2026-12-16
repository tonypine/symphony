package com.tonypine.symphony.qafixture;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.ContextMenu;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;

/**
 * The conformance suite's home view: Save sets the status to Saved, Name takes typing, Items
 * scrolls past the view, Hang blocks the main thread for 8 seconds (well past the suite's 2 second
 * bound), and a long press on Save opens its context menu, Copy.
 *
 * <p>The crowd is one container of 1,800 lines stacked on one point, then a button Collapse crowd
 * that reads Expand crowd once clicked: a find within the container reaches an element after more
 * than 1,000 siblings.
 *
 * <p>Drawn is a view that changes its colour at a tap, which no page source says.
 *
 * <p>Size is a spinner of Small and Large, and Density a radio group of Regular and Compact.
 *
 * <p>The view has no action bar and keeps clear of the system bars: targeting API 35 makes the window
 * edge to edge, so without the bars' insets as padding the top of the page (Save) lies under the
 * status bar or the action bar, and a tap on it never reaches it.
 */
public final class HomeActivity extends Activity {
  private static final int ITEM_COUNT = 30;
  private static final int ITEM_HEIGHT_DP = 48;
  private static final int ITEMS_HEIGHT_DP = 240;
  private static final long HANG_MS = 8_000;
  private static final int CROWD_LINES = 1_800;

  @Override
  protected void onCreate(Bundle state) {
    super.onCreate(state);
    requestWindowFeature(Window.FEATURE_NO_TITLE);
    LinearLayout page = new LinearLayout(this);
    page.setOrientation(LinearLayout.VERTICAL);
    int padding = dp(16);
    page.setPadding(padding, padding, padding, padding);
    page.setOnApplyWindowInsetsListener(HomeActivity::padForSystemBars);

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
    // Named by its hint alone, as most apps' fields are: a find by name must reach it after typing.
    name.setHint("Name");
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
    page.addView(drawn());
    page.addView(size());
    page.addView(density());
    page.addView(crowd());
    setContentView(page);
  }

  /** A view that fills at a tap, of which the page source says nothing. */
  private View drawn() {
    View drawn = new View(this);
    drawn.setId(R.id.drawn);
    drawn.setContentDescription("Drawn");
    drawn.setBackgroundColor(Color.LTGRAY);
    drawn.setOnClickListener(view -> view.setBackgroundColor(Color.BLUE));
    drawn.setLayoutParams(new LinearLayout.LayoutParams(dp(48), dp(24)));
    return drawn;
  }

  private Spinner size() {
    Spinner size = new Spinner(this);
    size.setId(R.id.size);
    size.setAdapter(new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item, new String[] {"Small", "Large"}));
    return size;
  }

  private RadioGroup density() {
    RadioGroup density = new RadioGroup(this);
    density.setId(R.id.density);
    density.setOrientation(LinearLayout.HORIZONTAL);
    for (String name : new String[] {"Regular", "Compact"}) {
      RadioButton button = new RadioButton(this);
      button.setId(View.generateViewId());
      button.setText(name);
      density.addView(button);
    }
    density.check(density.getChildAt(0).getId());
    return density;
  }

  /** The crowd: its lines lie under its button, which is drawn last and so takes the taps. */
  private FrameLayout crowd() {
    FrameLayout crowd = new FrameLayout(this);
    crowd.setId(R.id.crowd);
    crowd.setContentDescription("Crowd");
    for (int index = 1; index <= CROWD_LINES; index++) {
      TextView line = new TextView(this);
      line.setText("Line " + index);
      crowd.addView(line);
    }
    Button toggle = new Button(this);
    toggle.setText("Collapse crowd");
    toggle.setOnClickListener(view -> toggle.setText(toggle.getText().toString().equals("Collapse crowd") ? "Expand crowd" : "Collapse crowd"));
    crowd.addView(toggle);
    return crowd;
  }

  @Override
  public void onCreateContextMenu(ContextMenu menu, View view, ContextMenu.ContextMenuInfo info) {
    menu.add(0, R.id.copy, 0, "Copy");
  }

  /** The page's padding plus the system bars' insets, so no element lies under a bar. */
  @SuppressWarnings("deprecation")
  private static WindowInsets padForSystemBars(View page, WindowInsets insets) {
    int padding = Math.round(16 * page.getResources().getDisplayMetrics().density);
    page.setPadding(
        padding + insets.getSystemWindowInsetLeft(),
        padding + insets.getSystemWindowInsetTop(),
        padding + insets.getSystemWindowInsetRight(),
        padding + insets.getSystemWindowInsetBottom());
    return insets.consumeSystemWindowInsets();
  }

  private int dp(int value) {
    return Math.round(value * getResources().getDisplayMetrics().density);
  }
}
