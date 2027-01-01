! Una vez, al empezar a jugar.
subroutine al_empezar(yo)
  use edilpir
  integer, intent(in) :: yo
end subroutine

! En cada imagen. Segundos: lo que ha pasado desde la anterior.
subroutine al_actualizar(yo, segundos)
  use edilpir
  integer, intent(in) :: yo
  real, intent(in) :: segundos
end subroutine

! Cuando el jugador empieza a tocarlo.
subroutine al_tocar(yo, quien)
  use edilpir
  integer, intent(in) :: yo, quien
  call mensaje('Has tocado ' // nombre(yo))
end subroutine
