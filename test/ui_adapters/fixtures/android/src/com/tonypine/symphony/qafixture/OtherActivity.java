package com.tonypine.symphony.qafixture;

import android.app.Activity;
import android.os.Bundle;
import android.widget.TextView;

/** The conformance suite's other view: opening it replaces the home view, so its handles go stale. */
public final class OtherActivity extends Activity {
  @Override
  protected void onCreate(Bundle state) {
    super.onCreate(state);
    TextView other = new TextView(this);
    other.setId(R.id.other);
    other.setText("Other");
    setContentView(other);
  }
}
